# frozen_string_literal: true

require 'legion/mcp/tool_input_schema'
require 'legion/mcp/tool_names'

module Legion
  module MCP
    class ToolAdapter < ::MCP::Tool # rubocop:disable Metrics/ClassLength
      extend Legion::Logging::Helper

      class << self
        def sanitize_tool_name(name) = Legion::MCP::ToolNames.sanitize(name: name)

        def from_legion_tool(tool_class, safe_name: sanitize_tool_name(tool_class.tool_name), **)
          log.debug("[mcp][adapter] action=from_legion_tool tool=#{safe_name}")
          adapter = build_adapter(name: safe_name, description: tool_class.description, schema: tool_class.input_schema) do |arguments|
            result = tool_class.call(**arguments)
            if result.is_a?(Hash) && result[:content]
              content = result[:content].map do |c|
                { type: c[:type] || 'text', text: c[:text] || '' }
              end
              ::MCP::Tool::Response.new(content, error: result[:error] || false)
            else
              text = result.is_a?(String) ? result : Legion::JSON.dump(result)
              ::MCP::Tool::Response.new([{ type: 'text', text: text }], error: result.is_a?(Hash) && result[:error])
            end
          rescue NameError, TypeError, ArgumentError, FrozenError
            raise
          rescue StandardError => e
            Legion::MCP::ToolAdapter.handle_exception(e, level:     :warn,
                                                         operation: 'legion.mcp.tool_adapter.from_legion_tool')
            ::MCP::Tool::Response.new([{ type: 'text', text: Legion::JSON.dump({ error: e.message }) }], error: true)
          end
          adapter.define_singleton_method(:legion_tool_class) { tool_class }
          adapter
        end

        # Builds an MCP tool from a Settings::Extensions registry entry hash.
        # If the entry contains a loaded tool_class, delegates to from_legion_tool.
        # Otherwise builds a thin adapter from the metadata alone.
        def from_registry_entry(entry) = registry_tool(entry: entry)

        def registry_tool(entry:, name: nil, **)
          tool_class = entry[:tool_class]
          loaded = tool_class.is_a?(Class) && tool_class.respond_to?(:tool_name)
          name ||= sanitize_tool_name(loaded ? tool_class.tool_name : entry[:name])
          log.debug("[mcp][adapter] action=from_registry_entry name=#{name} dispatch_type=#{entry[:dispatch_type]}")
          adapter = if loaded
                      from_legion_tool(tool_class, safe_name: name)
                    else
                      build_from_metadata(entry, entry_name: name)
                    end
          # Keep the original entry for reverse lookup. Remote dispatch also
          # needs its unmodified server-side name, never the protocol alias.
          adapter.define_singleton_method(:legion_tool_entry) { entry }
          adapter
        end

        private

        def build_adapter(name:, description:, schema:, **, &handler)
          adapter = Class.new(::MCP::Tool)
          adapter.tool_name(name)
          adapter.description(description)
          adapter.input_schema(Legion::MCP::ToolInputSchema.wrap(schema: schema || { properties: {} }))
          adapter.define_singleton_method(:call) do |**params|
            handler.call(Legion::MCP::ToolInputSchema.normalize(arguments: params, schema: input_schema))
          end
          adapter
        end

        def dispatch_tool_class(klass, name, args)
          if klass.respond_to?(:call)
            klass.call(**args)
          elsif klass.respond_to?(:new)
            instance = klass.new
            return { error: "Tool #{name} instance does not implement call" } unless instance.respond_to?(:call)

            dispatch_tool_instance(instance, name, args)
          else
            { error: "Tool #{name} has no executable class" }
          end
        end

        def dispatch_tool_instance(instance, _name, args)
          call_method = instance.method(:call)
          return instance.call if call_method.arity.zero? && args.empty?

          # An ArgumentError can come from inside the tool after it has already run.
          parameters = call_method.parameters
          return instance.call(args) if parameters.assoc(:req)
          return instance.call(**args) if parameters.assoc(:keyrest)

          keywords = parameters.filter_map { |type, name| name if %i[key keyreq].include?(type) }
          return instance.call(args) if keywords.empty?
          # Legacy handlers can take an options hash plus named control keywords.
          # Keep an unrecognized key in the original hash, including sibling keys.
          return instance.call(args) if (parameters.assoc(:opt) || parameters.assoc(:rest)) && (args.keys - keywords).any?

          instance.call(**args)
        end

        def result_to_response(result)
          if result.is_a?(Hash) && result[:content]
            content = result[:content].map { |c| { type: c[:type] || 'text', text: c[:text] || '' } }
            ::MCP::Tool::Response.new(content, error: result[:error] || false)
          else
            error = result.is_a?(Hash) ? !result[:error].nil? : false
            text = result.is_a?(String) ? result : Legion::JSON.dump(result)
            ::MCP::Tool::Response.new([{ type: 'text', text: text }], error: error)
          end
        end

        def build_from_metadata(entry, entry_name:)
          log.debug("[mcp][adapter] action=build_from_metadata tool=#{entry_name} " \
                    "dispatch_type=#{entry[:dispatch_type]}")
          entry_desc   = entry[:description] || ''
          entry_schema = entry[:input_schema].is_a?(Hash) ? entry[:input_schema] : { properties: {} }
          build_adapter(name: entry_name, description: entry_desc, schema: entry_schema) do |args|
            result = if entry[:dispatch_type] == :mcp_remote
                       server_name = entry[:mcp_server] || entry[:extension]&.sub(/\Amcp:/, '')
                       conn = Legion::MCP::Client::Pool.connection_for(server_name)
                       raise "MCP server #{server_name} not available" unless conn

                       conn.call_tool(name: entry[:name], arguments: args,
                                      context: TracingContext.current)
                     else
                       dispatch_tool_class(entry[:tool_class], entry[:name], args)
                     end
            result_to_response(result)
          rescue NameError, TypeError, ArgumentError, FrozenError
            raise
          rescue StandardError => e
            Legion::MCP::ToolAdapter.handle_exception(e, level:     :warn,
                                                         operation: 'legion.mcp.tool_adapter.build_from_metadata')
            ::MCP::Tool::Response.new([{ type: 'text', text: Legion::JSON.dump({ error: e.message }) }], error: true)
          end
        end
      end
    end
  end
end
