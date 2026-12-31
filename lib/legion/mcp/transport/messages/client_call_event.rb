# frozen_string_literal: true

require 'legion/mcp/transport/messages/audit_event'

module Legion
  module MCP
    module Transport
      module Messages
        class ClientCallEvent < Legion::MCP::Transport::Messages::AuditEvent
          include Legion::Logging::Helper

          def routing_key
            @options[:routing_key] || 'mcp.audit.client_call'
          end
        end
      end
    end
  end
end
