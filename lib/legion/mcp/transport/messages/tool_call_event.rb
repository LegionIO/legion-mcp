# frozen_string_literal: true

require_relative 'audit_event'

module Legion
  module MCP
    module Transport
      module Messages
        class ToolCallEvent < AuditEvent
          def routing_key
            @options[:routing_key] || 'mcp.audit.tool_call'
          end
        end
      end
    end
  end
end
