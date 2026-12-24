# frozen_string_literal: true

module Legion
  module MCP
    module Transport
      module Messages
        class AuditEvent < Legion::Transport::Message
          def initialize(**options)
            # Transport reserves :timestamp for the integer AMQP publish time.
            # The ISO 8601 value belongs to the event in the JSON body.
            @event_timestamp = options.delete(:timestamp) if options[:timestamp].is_a?(String)
            super
          end

          def message
            return super unless @event_timestamp

            super.merge(timestamp: @event_timestamp)
          end

          def exchange
            Exchanges::Audit
          end

          def type
            'mcp_audit'
          end
        end
      end
    end
  end
end
