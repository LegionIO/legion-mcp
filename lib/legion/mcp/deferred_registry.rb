# frozen_string_literal: true

module Legion
  module MCP
    module DeferredRegistry
      extend Legion::Logging::Helper

      # Tools that are ALWAYS fully loaded (never deferred).
      # These are high-frequency entry points or meta-tools.
      ALWAYS_LOADED = %w[
        legion.do
        legion.tools
        legion.run_task
        legion.list_tasks
        legion.get_task
        legion.get_status
        legion.describe_runner
        legion.plan_action
        legion.query_knowledge
        legion.knowledge_context
        legion.knowledge_health
        legion.absorb
        legion.get_task_logs
      ].freeze

      module_function

      def enabled?
        Legion::Settings.dig(:mcp, :deferred_loading, :enabled) != false
      end

      def always_loaded_tools
        base = ALWAYS_LOADED.dup
        if Legion::Settings::Extensions.respond_to?(:filter_tools)
          always_entries = Legion::Settings::Extensions.filter_tools(deferred: false)
          if always_entries.is_a?(Array) && always_entries.any?
            names = Legion::MCP::ToolNames.assign(entries: Legion::Settings::Extensions.tools)
            base |= always_entries.map do |entry|
              names.fetch(entry[:name].to_s) { Legion::MCP::ToolAdapter.sanitize_tool_name(entry[:name]) }
            end
          end
        end
        custom = Legion::Settings.dig(:mcp, :deferred_loading, :always_loaded)
        custom.is_a?(Array) ? (base | custom) : base
      end

      def deferred?(tool_class)
        return false unless enabled?

        name = tool_class.respond_to?(:tool_name) ? tool_class.tool_name : tool_class.name
        !always_loaded_tools.include?(name)
      end

      def deferred_entry(tool_class)
        tool_class.to_h.slice(:name, :description, :inputSchema)
      end

      def build_tools_list(tool_classes)
        deferred_count = 0
        always = always_loaded_tools if enabled?
        result = tool_classes.map do |tc|
          if always && !always.include?(tc.tool_name)
            deferred_count += 1
            deferred_entry(tc)
          else
            tc.to_h
          end
        end
        log.debug("[mcp][deferred] action=build_tools_list total=#{result.size} " \
                  "deferred=#{deferred_count} full=#{result.size - deferred_count}")
        result
      end

      def resolve_schemas(tool_names, tool_classes)
        log.debug("[mcp][deferred] action=resolve_schemas requested=#{tool_names.size}")
        result = tool_names.filter_map do |name|
          tc = tool_classes.find { |klass| klass.tool_name == name }
          next unless tc

          tc.to_h
        end
        log.debug("[mcp][deferred] action=resolve_schemas.complete resolved=#{result.size}")
        result
      end
    end
  end
end
