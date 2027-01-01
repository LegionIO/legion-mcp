# frozen_string_literal: true

require 'legion/mcp/observer'
require 'legion/mcp/tracing_context'
require 'legion/mcp/utils'
require 'legion/mcp/usage_filter'
require 'legion/mcp/tools_loader'
require 'legion/mcp/tool_adapter'
require 'legion/mcp/context_compiler'
require 'legion/mcp/embedding_index'
require 'legion/mcp/cold_start'
require 'legion/mcp/gap_detector'
require 'legion/mcp/function_discovery'
require 'legion/mcp/self_generate'
require 'legion/mcp/structural_index'
require 'legion/mcp/state_tracker'
require 'legion/mcp/tool_quality'
require 'legion/mcp/deferred_registry'
require 'legion/mcp/catalog_dispatcher'
require 'legion/mcp/dynamic_injector'
require 'legion/mcp/resources/runner_catalog'
require 'legion/mcp/resources/extension_info'

module Legion
  module MCP
    module Server # rubocop:disable Metrics/ModuleLength
      extend Legion::Logging::Helper

      # MCP-specific tools not owned by any extension.
      # All extension-owned tools are discovered via Legion::Settings::Extensions.
      MCP_SPECIFIC_TOOLS = [
        Legion::MCP::Tools::RunTask,
        Legion::MCP::Tools::PlanAction,
        Legion::MCP::Tools::DiscoverTools,
        Legion::MCP::Tools::StructuralIndexTool,
        Legion::MCP::Tools::ToolAudit,
        Legion::MCP::Tools::StateDiff,
        Legion::MCP::Tools::SearchSessions,
        Legion::MCP::Tools::SkillList,
        Legion::MCP::Tools::SkillDescribe,
        Legion::MCP::Tools::SkillInvoke,
        Legion::MCP::Tools::SkillCancel
      ].freeze

      @tool_registry = Concurrent::Array.new(MCP_SPECIFIC_TOOLS)
      @tool_registry_lock = Mutex.new

      # The SDK's completion callback gets request metadata but no return
      # value. Capture the outcome in the same request's instrumentation hash.
      # Keep the original handler, including any existing tracing integration.
      class ToolObservation
        include Legion::Logging::Helper

        def initialize(handler:, **)
          @handler = handler
        end

        def call(data, &)
          return @handler.call(data, &) unless data[:method] == 'tools/call'

          data[:tool_returned] = false
          result = @handler.call(data, &)
          data[:tool_returned] = true
          data[:error] ||= :tool_error if result.is_a?(Hash) && result[:isError]
          result
        end
      end
      private_constant :ToolObservation

      class << self # rubocop:disable Metrics/ClassLength
        attr_reader :current_identity, :conversation_id, :trace_id

        # A host reload can retire the Settings entry between SDK builds.
        # Listing and permission checks must see the withdrawal immediately.
        def tool_registry
          @tool_registry.reject { |tool| retired_host_tool?(tool: tool) }.freeze
        end

        def rebuild_tool_registry(tools: [], **)
          # Schema callbacks run before publication; a failed build retains the old snapshot.
          adapters = Legion::MCP::CatalogDispatcher.generate_tools_from_catalog(builtins: MCP_SPECIFIC_TOOLS)
          replacement = (MCP_SPECIFIC_TOOLS + tools + adapters).uniq(&:tool_name)
          @tool_registry_lock.synchronize do
            @tool_registry = Concurrent::Array.new(replacement)
            reset_caches!
          end
        end

        def register_tools(tools:, **)
          @tool_registry_lock.synchronize do
            replacement = @tool_registry.to_h { |tool| [tool.tool_name, tool] }
            tools.each do |tool|
              previous = replacement[tool.tool_name]
              replacement[tool.tool_name] = tool unless previous && !retired_host_tool?(tool: previous)
            end
            @tool_registry = Concurrent::Array.new(replacement.values)
            reset_caches!
          end
        end

        def register_tool(tool_class)
          @tool_registry_lock.synchronize do
            index = @tool_registry.index { |tc| tc.tool_name == tool_class.tool_name }
            return if index && !retired_host_tool?(tool: @tool_registry[index])

            if index
              @tool_registry[index] = tool_class
            else
              @tool_registry << tool_class
            end
            reset_caches!
            log.info("[mcp] server.tool.registered #{Legion::MCP::Utils.format_fields(
              tool_name: tool_class.tool_name, registry_size: @tool_registry.size
            )}")
          end
        end

        def unregister_tool(tool_name)
          @tool_registry_lock.synchronize do
            @tool_registry.reject! { |tc| tc.tool_name == tool_name }
            reset_caches!
            log.info("[mcp] server.tool.unregistered #{Legion::MCP::Utils.format_fields(
              tool_name: tool_name, registry_size: @tool_registry.size
            )}")
          end
        end

        def reset_caches!
          Legion::MCP::ContextCompiler.reset!
        end

        def build(identity: nil, warm_embeddings: true, **)
          identity = identity&.dup&.freeze
          context = {
            identity:        identity,
            conversation_id: Legion::MCP::TracingContext.generate_conversation_id,
            trace_id:        Legion::MCP::TracingContext.generate_trace_id
          }.freeze
          prepare_build(context: context)
          tools = Legion::MCP::ToolGovernance.filter_tools(tool_registry.dup, identity)

          server = ::MCP::Server.new(
            name:               'legion',
            version:            defined?(Legion::VERSION) ? Legion::VERSION : Legion::MCP::VERSION,
            instructions:       instructions,
            tools:              tools,
            server_context:     context,
            resources:          Legion::MCP::Resources::ExtensionInfo.static_resources,
            resource_templates: Legion::MCP::Resources::ExtensionInfo.resource_templates
          )

          configure_server(server, context: context)
          populate_embedding_index if warm_embeddings

          log.info("[mcp] server.build.complete #{Legion::MCP::Utils.format_fields(
            identity: Legion::MCP::Utils.summarize_identity(identity),
            tool_count: tools.size, registry_size: tool_registry.size,
            resource_count: server.resources.size
          )}")
          server
        end

        # The host supplies an authenticated principal and exact protocol names.
        # A background job must not rediscover tools, warm embeddings or change the
        # identity used by the shared server. A new grant requires a new session.
        def for_tools(identity:, names:, conversation_id: nil, trace_id: nil, **, &current)
          raise ArgumentError, 'A scoped tool session requires a bound user or worker' unless bound_identity?(identity: identity)

          unless names.is_a?(Array) && names.all? { |name| name.is_a?(String) && !name.strip.empty? }
            raise ArgumentError, 'Tool names must be an array of nonempty strings'
          end

          context = Ractor.make_shareable({
                                            identity:        identity,
                                            conversation_id: conversation_id || Legion::MCP::TracingContext.generate_conversation_id,
                                            trace_id:        trace_id || Legion::MCP::TracingContext.generate_trace_id
                                          }, copy: true)
          selected = tool_registry.select { |tool| names.include?(tool.tool_name) }
          allowed = Legion::MCP::ToolGovernance.filter_tools(selected, context[:identity])
          granted = allowed.to_h { |tool| [tool.tool_name, tool] }.freeze
          scope = -> { current && !current.call ? {} : granted }
          server = ::MCP::Server.new(name: 'legion', version: Legion::MCP::VERSION, tools: allowed, server_context: context)
          discovery = install_deferred_tools_list_handler(server, identity: context[:identity], scope: scope)
          install_tracing_tool_call_handler(server, context: context, scope: scope, discovery: discovery)
          server
        end

        def populate_embedding_index(embedder: Legion::MCP::EmbeddingIndex.default_embedder, **)
          return unless embedder

          # A registry reset can race with a previous reader filling the keyword cache.
          index = Legion::MCP::EmbeddingIndex.build_from_tool_data(embedder: embedder) do
            Legion::MCP::ContextCompiler.build_tool_index.values
          end
          log.info("[mcp] server.embedding_index.populated #{Legion::MCP::Utils.format_fields(
            tool_count: index.size
          )}")
        end

        def wire_observer(data)
          return unless data[:method] == 'tools/call' && data[:tool_name]

          duration_ms = (data[:duration].to_f * 1000).to_i
          params_keys = data[:tool_arguments].respond_to?(:keys) ? data[:tool_arguments].keys : []
          error = data[:error]
          error ||= :cancelled if data[:cancelled]
          error ||= :incomplete if data[:tool_returned] == false
          success = error.nil?
          request_id = Legion::MCP::Utils.request_id_from(data[:tool_arguments])

          log.info("[mcp] server.tool_call.complete #{Legion::MCP::Utils.format_fields(
            request_id: request_id, tool_name: data[:tool_name],
            success: success, duration_ms: duration_ms,
            params_keys: params_keys, error: error
          )}")

          Legion::MCP::Observer.record(
            tool_name:   data[:tool_name],
            duration_ms: duration_ms,
            success:     success,
            params_keys: params_keys,
            error:       error
          )

          # Pattern promotion for legion.do is handled inside DoAction itself
          # (which knows the actual resolved tool name). For other tools called
          # directly, we record the intent+result here if an intent is present.
          return if data[:tool_name] == 'legion.do'
          return unless data[:tool_arguments]&.dig(:intent)

          observer_args = {
            intent:    data[:tool_arguments][:intent],
            tool_name: data[:tool_name],
            success:   success
          }
          observer_args[:request_id] = request_id if request_id

          Legion::MCP::Observer.record_intent_with_result(**observer_args)
        end

        def build_filtered_tool_list(keywords: [], identity: @current_identity)
          registry = tool_registry
          governed = Legion::MCP::ToolGovernance.filter_tools(registry, identity)
          by_name = governed.to_h { |tool| [tool.respond_to?(:tool_name) ? tool.tool_name : tool.name, tool] }
          ranked = Legion::MCP::UsageFilter.ranked_tools(by_name.keys, keywords: keywords)
          result = ranked.filter_map { |name| by_name[name] }
          log.debug("[mcp][server] action=build_filtered_tool_list tools_before=#{registry.size} " \
                    "governed=#{governed.size} tools_after=#{result.size} " \
                    "identity=#{Legion::MCP::Utils.summarize_identity(identity)} keywords=#{keywords.size}")
          result
        end

        private

        def bound_identity?(identity:, **)
          return false unless identity.is_a?(Hash) && identity.keys.all?(Symbol)

          identity.values_at(:user_id, :worker_id).any? do |id|
            (id.is_a?(String) && !id.strip.empty?) || (id.is_a?(Integer) && id.positive?)
          end
        end

        def prepare_build(context:)
          discovered = Legion::MCP::FunctionDiscovery.discover_sources
          rebuild_tool_registry(tools: discovered)
          @current_identity = context[:identity]
          @conversation_id = context[:conversation_id]
          @trace_id = context[:trace_id]

          log.info("[mcp] server.build.start #{Legion::MCP::Utils.format_fields(
            identity:        Legion::MCP::Utils.summarize_identity(context[:identity]),
            registry_size:   tool_registry.size,
            governance:      Legion::MCP::ToolGovernance.governance_enabled?,
            conversation_id: context[:conversation_id]
          )}")
        end

        def configure_server(server, context:)
          ::MCP.configure do |config|
            handler = config.around_request
            config.around_request = ToolObservation.new(handler: handler) unless handler.is_a?(ToolObservation)
            config.instrumentation_callback = ->(data) { Legion::MCP::Server.wire_observer(data) }
          end

          discovery = install_deferred_tools_list_handler(server, identity: context[:identity])
          install_tracing_tool_call_handler(server, context: context, discovery: discovery)
          register_mcp_tools_in_settings_extensions

          Legion::MCP::Patterns::Store.hydrate_from_l2
          Legion::MCP::ColdStart.load_community_patterns

          Legion::MCP::Resources::RunnerCatalog.register(server)
          Legion::MCP::Resources::ExtensionInfo.register_read_handler(server)

          hydrate_override_confidence
        end

        def register_mcp_tools_in_settings_extensions
          log.debug("[mcp][server] action=register_mcp_tools_in_settings_extensions count=#{MCP_SPECIFIC_TOOLS.size}")
          MCP_SPECIFIC_TOOLS.each do |tool_class|
            Legion::Settings::Extensions.register_tool(tool_class.tool_name, {
                                                         description:   tool_class.description,
                                                         input_schema:  tool_class.input_schema,
                                                         tool_class:    tool_class,
                                                         dispatch_type: :class_call,
                                                         extension:     'legion-mcp',
                                                         source:        :mcp_builtin,
                                                         mcp_tier:      tool_class.respond_to?(:mcp_tier) ? tool_class.mcp_tier : nil
                                                       })
          end
        end

        def hydrate_override_confidence
          return unless defined?(Legion::LLM::OverrideConfidence)
          return unless Legion::LLM::OverrideConfidence.respond_to?(:hydrate_from_l2)

          log.debug('[mcp][server] action=hydrate_override_confidence')
          Legion::LLM::OverrideConfidence.hydrate_from_l2
          Legion::LLM::OverrideConfidence.hydrate_from_apollo if Legion::LLM::OverrideConfidence.respond_to?(:hydrate_from_apollo)
        end

        def scoped_tools(scope:, identity:, **)
          active = tool_registry.to_h { |tool| [tool.tool_name, tool] }
          granted = scope.call.values.select do |tool|
            current_registration?(original: tool, active: active[tool.tool_name])
          end
          Legion::MCP::ToolGovernance.filter_tools(granted, identity)
        end

        def install_deferred_tools_list_handler(server, identity:, scope: nil, **)
          original = server.tools
          available = lambda do
            if scope
              scoped_tools(scope: scope, identity: identity)
            else
              build_filtered_tool_list(identity: identity).select do |tool|
                current_registration?(original: original[tool.tool_name], active: tool)
              end
            end
          end
          builtin = Legion::MCP::Tools::DiscoverTools
          if original[builtin.tool_name].equal?(builtin)
            discovery = builtin.for_session(&available)
            server.tools = original.merge(builtin.tool_name => discovery)
          end

          handlers = server.instance_variable_get(:@handlers)
          return discovery unless handlers

          handlers[::MCP::Methods::TOOLS_LIST] = lambda { |_request|
            tool_list = Legion::MCP::DeferredRegistry.build_tools_list(available.call)
            log.info("[mcp] server.tools.list #{Legion::MCP::Utils.format_fields(
              total: tool_list.size
            )}")
            { tools: tool_list }
          }
          discovery
        end

        def install_tracing_tool_call_handler(server, context:, scope: nil, discovery: nil, **)
          tracing_mod = build_tracing_module(context: context, scope: scope, discovery: discovery)
          server.singleton_class.prepend(tracing_mod)
        end

        # Only the host owns these registrations. A new literal name also
        # takes precedence over a previously assigned protocol alias.
        def retired_host_tool?(tool:, **)
          return false unless tool.respond_to?(:legion_tool_entry)

          entry = tool.legion_tool_entry
          return false unless %i[tools_discovery mcp_remote].include?(entry[:source])
          return true unless Legion::Settings::Extensions.find_tool(entry[:name]) == entry

          entry[:name] != tool.tool_name && Legion::Settings::Extensions.find_tool(tool.tool_name)&.fetch(:name) == tool.tool_name
        end

        # A retained SDK server may still own the old adapter after a rebuild.
        # Reusing its alias does not transfer the original registration.
        def current_registration?(original:, active:, **)
          return true if original.equal?(active)
          return false unless original.respond_to?(:legion_tool_entry) && active.respond_to?(:legion_tool_entry)

          original.legion_tool_entry == active.legion_tool_entry
        end

        def permitted_tool?(scope:, name:, tool:, context:, **)
          # Only registry adapters need a second registration check here.
          if tool.respond_to?(:legion_tool_entry)
            active = @tool_registry.find { |candidate| candidate.tool_name == name }
            return false if retired_host_tool?(tool: tool)
            return false unless current_registration?(original: tool, active: active)
          end
          if scope
            active = tool_registry.find { |entry| entry.tool_name == name }
            return false unless scope.call[name].equal?(tool) && current_registration?(original: tool, active: active)
          end

          Legion::MCP::ToolGovernance.filter_tools([tool], context[:identity]).any?
        end

        def start_tool_trace(context:, request:, **)
          trace = {
            request_id:   Legion::MCP::TracingContext.generate_request_id(request&.dig(:_meta, :progressToken)),
            exchange_id:  Legion::MCP::TracingContext.generate_exchange_id,
            tool_call_id: Legion::MCP::TracingContext.generate_tool_call_id
          }
          Legion::MCP::TracingContext.set(conversation_id: context[:conversation_id], trace_id: context[:trace_id], **trace)
          trace
        end

        def build_tracing_module(context:, scope: nil, discovery: nil, **)
          server_mod = self
          Module.new do
            define_method(:call_tool) do |request, **options|
              previous = Legion::MCP::TracingContext.current if scope
              trace = server_mod.send(:start_tool_trace, context: context, request: request)

              start_time = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              tool = tools[request&.dig(:name)]
              # Only this session's own discovery class represents the built-in grant.
              tool = Legion::MCP::Tools::DiscoverTools if discovery && tool.equal?(discovery)
              permitted = -> { server_mod.send(:permitted_tool?, scope: scope, name: request[:name], tool: tool, context: context) }
              allowed = !tool || permitted.call
              if allowed
                result = super(server_mod.send(:normalize_tool_request, request: request, tool: tool), **options)
                # An operation can lose its owner or permission while waiting on a tool.
                allowed = permitted.call if scope && tool
              end
              unless allowed
                add_instrumentation_data(tool_name: request[:name], tool_arguments: request[:arguments], error: :permission_denied)
                result = error_tool_response("Permission denied for tool: #{request[:name]}")
              end
              elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - start_time) * 1000).round(1)

              server_mod.send(:emit_server_audit, context: context, params: request, result: result, duration_ms: elapsed, **trace)

              result
            ensure
              previous ? Legion::MCP::TracingContext.set(**previous) : Legion::MCP::TracingContext.clear
            end
          end
        end

        # Built-in and discovered tools use the SDK directly. Adapters also
        # run in request-local SDK servers and handle their own normalization.
        def normalize_tool_request(request:, tool:, **)
          return request unless tool && request[:arguments].is_a?(Hash)

          schema = tool.input_schema
          return request unless schema.instance_of?(::MCP::Tool::InputSchema)

          request.merge(arguments: Legion::MCP::ToolInputSchema.normalize(arguments: request[:arguments], schema: schema))
        end

        def emit_server_audit(context:, params:, result:, request_id:, exchange_id:, tool_call_id:, duration_ms:) # rubocop:disable Metrics/ParameterLists
          tool_name = params&.dig(:name)
          status = result.is_a?(Hash) && result[:isError] ? :error : :success

          Legion::MCP::Audit.emit_tool_call(
            conversation_id: context[:conversation_id],
            request_id:      request_id,
            exchange_id:     exchange_id,
            tool_call_id:    tool_call_id,
            tool_name:       tool_name,
            arguments:       Legion::MCP::Utils.summarize_params(params&.dig(:arguments)),
            result:          Legion::MCP::Utils.summarize_result(result),
            status:          status,
            duration_ms:     duration_ms,
            caller:          context[:identity],
            source:          { type: :mcp_server },
            trace_id:        context[:trace_id],
            timestamp:       Time.now.utc.iso8601
          )
        rescue NameError, TypeError, ArgumentError, FrozenError
          raise
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: 'mcp.server.emit_audit')
        end

        def instructions
          <<~TEXT
            Legion is an async job engine. You can run tasks, create chains and relationships between services, manage extensions, and query system status.

            Use `legion.run_task` with dot notation (e.g., "http.request.get") for quick task execution.
            Use `legion.describe_runner` to discover available functions on a runner.
            CRUD tools follow the pattern: legion.list_*, legion.create_*, legion.get_*, legion.update_*, legion.delete_*.
          TEXT
        end
      end
    end
  end
end
