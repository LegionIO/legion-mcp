# frozen_string_literal: true

require_relative 'audit_event'

module Legion
  module MCP
    module Transport
      module Messages
        class ClientCallEvent < AuditEvent
          def routing_key
            @options[:routing_key] || 'mcp.audit.client_call'
          end
        end
      end
    end
  end
end
