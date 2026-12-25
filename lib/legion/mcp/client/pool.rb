# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'concurrent/map'
require 'legion/logging/helper'
require 'legion/mcp/client/connection'
require 'legion/mcp/client/server_registry'
require 'legion/settings/extensions'
require 'timeout'

module Legion
  module MCP
    module Client
      module Pool
        @connections = Concurrent::AtomicReference.new(Concurrent::Map.new)

        class << self
          include Legion::Logging::Helper

          # Preserve the positional server name used by the adapter and the LLM dispatcher.
          def connection_for(server_name, **)
            connections = @connections.get
            config = Legion::MCP::Client::ServerRegistry.servers[server_name]
            pooled_connection(connections: connections, name: server_name, config: config) if config
          end

          def all_tools(**)
            discover(force_refresh: false)
          end

          def refresh_tools!(**)
            discover(force_refresh: true)
          end

          def reset!(**)
            # Detach the entire pool before closing any potentially slow transport.
            retired = @connections.get_and_set(Concurrent::Map.new)
            log.debug("[mcp][pool] action=reset connections=#{retired.size}")
            retired.each_value do |connection|
              connection.disconnect
            rescue Legion::MCP::Client::ConnectionError, IOError, SystemCallError, Timeout::Error => e
              handle_exception(e, level: :warn, operation: 'legion.mcp.client.pool.reset!')
            end
            {}
          end

          private

          def pooled_connection(connections:, name:, config:, **)
            # Construction only records configuration. The connection owns remote I/O.
            connection = connections.compute_if_absent(name) do
              Legion::MCP::Client::Connection.new(name: name, **config.except(:registered_at, :source))
            end
            connection if @connections.get.equal?(connections)
          end

          def discover(force_refresh:, **)
            connections = @connections.get
            healthy = Legion::MCP::Client::ServerRegistry.healthy_servers
            action = force_refresh ? 'refresh_tools!' : 'all_tools'
            log.debug("[mcp][pool] action=#{action} healthy_servers=#{healthy.size}")
            healthy.flat_map do |name, config|
              break [] unless @connections.get.equal?(connections)

              connection = pooled_connection(connections: connections, name: name, config: config)
              next [] unless connection

              tools = connection.tools(force_refresh: force_refresh)
              # A late response from an old pool must not publish into its replacement.
              break [] unless @connections.get.equal?(connections)

              tools.map { |tool| register_tool(server: name, tool: tool) }
            rescue Legion::MCP::Client::ConnectionError, IOError, SystemCallError, Timeout::Error => e
              handle_exception(e, level: :warn, operation: "legion.mcp.client.pool.#{action}", server: name)
              break [] unless @connections.get.equal?(connections)

              # A failed forced refresh does not invalidate an existing connection's cache.
              Legion::MCP::Client::ServerRegistry.mark_unhealthy(name) unless force_refresh && connection&.connected?
              []
            end
          end

          def register_tool(server:, tool:, **)
            entry = {
              name:          tool[:name],
              description:   tool[:description],
              input_schema:  tool[:input_schema],
              tool_class:    nil,
              dispatch_type: :mcp_remote,
              extension:     "mcp:#{server}",
              source:        :mcp_remote,
              mcp_server:    server
            }
            Legion::Settings::Extensions.register_tool(tool[:name], entry)
            entry
          end
        end
      end
    end
  end
end
