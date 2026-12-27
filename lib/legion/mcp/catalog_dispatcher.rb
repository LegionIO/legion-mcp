# frozen_string_literal: true

require 'timeout'

require 'legion/mcp/utils'
require 'legion/mcp/tool_adapter'

module Legion
  module MCP
    module CatalogDispatcher
      extend Legion::Logging::Helper

      module_function

      def mcp_log(level, event, **fields)
        log.public_send(level, "[mcp] #{event} #{Legion::MCP::Utils.format_fields(fields)}")
      end

      def dispatch(runner_class:, function:, params:, source: :mcp)
        mcp_log :info, 'catalog.dispatch.start',
                runner_class: runner_class, function: function, source: source,
                params: Legion::MCP::Utils.summarize_params(params)
        unless defined?(Legion::Ingress)
          mcp_log :warn, 'catalog.dispatch.skipped',
                  runner_class: runner_class, function: function,
                  reason: 'ingress unavailable'
          return nil
        end

        result = Legion::Ingress.run(
          payload:       params,
          runner_class:  runner_class,
          function:      function.to_sym,
          source:        source,
          check_subtask: true,
          generate_task: true
        )
        mcp_log :info, 'catalog.dispatch.complete',
                runner_class: runner_class, function: function, source: source,
                result: Legion::MCP::Utils.summarize_result(result)
        result
      end

      def build_tool_class(entry)
        runner_class_str = entry[:runner_class]
        function_name    = entry[:function]
        tool_name_val    = entry[:tool_name]
        desc             = entry[:description]
        schema           = entry[:input_schema] || { properties: {} }
        category         = entry[:category]
        tier             = entry[:tier]

        klass = Class.new(::MCP::Tool) do
          tool_name tool_name_val
          description desc
          input_schema(schema)
          define_singleton_method(:mcp_category) { category }
          define_singleton_method(:mcp_tier)     { tier }
          define_singleton_method(:catalog_entry) { true }
        end
        klass.extend(Legion::Logging::Helper)

        wire_dispatch(klass, runner_class_str, function_name, tool_name_val)
        klass
      end

      def wire_dispatch(klass, runner_class_str, function_name, tool_name_val)
        klass.define_singleton_method(:call) do |**params|
          log.info("[mcp] catalog.tool_call.start #{Legion::MCP::Utils.format_fields(
            tool_name: tool_name_val, runner_class: runner_class_str,
            function: function_name, params: Legion::MCP::Utils.summarize_params(params)
          )}")
          result = Legion::MCP::CatalogDispatcher.dispatch(runner_class: runner_class_str, function: function_name, params: params)

          if result.nil?
            text = Legion::JSON.dump({ error: 'Ingress not available' })
            ::MCP::Tool::Response.new([{ type: 'text', text: text }], error: true)
          else
            text = Legion::JSON.dump(result)
            response = ::MCP::Tool::Response.new([{ type: 'text', text: text }], error: Legion::MCP::ToolResult.failed?(result: result))
            log.info("[mcp] catalog.tool_call.complete #{Legion::MCP::Utils.format_fields(
              tool_name: tool_name_val, runner_class: runner_class_str,
              function: function_name, result: Legion::MCP::Utils.summarize_result(response)
            )}")
            response
          end
        rescue NameError, TypeError, ArgumentError, FrozenError
          raise
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'legion.mcp.catalog_dispatcher.call')
          text = Legion::JSON.dump({ error: e.message })
          ::MCP::Tool::Response.new([{ type: 'text', text: text }], error: true)
        end
      end

      def generate_tools_from_catalog
        return [] unless Legion::Settings::Extensions.respond_to?(:tools)

        entries = Legion::Settings::Extensions.tools
        names = Legion::MCP::ToolNames.assign(entries: entries)
        entries.filter_map do |entry|
          Legion::MCP::ToolAdapter.registry_tool(entry: entry, name: names.fetch(entry.fetch(:name).to_s))
        rescue IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :warn, operation: 'legion.mcp.catalog_dispatcher.generate_tools_from_catalog')
          nil
        end
      end
    end
  end
end
