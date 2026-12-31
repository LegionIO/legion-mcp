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
        @publication_lock = Mutex.new

        class << self
          include Legion::Logging::Helper

          # Preserve the positional server name used by the adapter and the LLM dispatcher.
          def connection_for(server_name, **)
            server_name = server_name.to_s
            connections = @connections.get
            config = Legion::MCP::Client::ServerRegistry.servers[server_name]
            pooled_connection(connections: connections, name: server_name, config: config) if config
          end

          def all_tools
            discover(force_refresh: false)
          end

          def refresh_tools!
            discover(force_refresh: true)
          end

          def reset!
            # Withdraw ownership before waiting on any slow transport.
            retired = @publication_lock.synchronize do
              previous = @connections.get_and_set(Concurrent::Map.new)
              previous.each_key { |name| Legion::MCP::Client::ServerRegistry.withdraw_tools(server: name) }
              previous
            end
            retired.each_value { |connection| disconnect(connection: connection) }
            {}
          end

          def register(server_name, **config)
            name = server_name.to_s
            retired = nil
            result = @publication_lock.synchronize do
              registration = Legion::MCP::Client::ServerRegistry.register(name, **config)
              retired = @connections.get.delete(name)
              Legion::MCP::Client::ServerRegistry.withdraw_tools(server: name)
              registration
            end
            disconnect(connection: retired) if retired
            result
          end

          def deregister(server_name, **)
            name = server_name.to_s
            retired = @publication_lock.synchronize do
              connection = @connections.get.delete(name)
              Legion::MCP::Client::ServerRegistry.withdraw_tools(server: name)
              connection
            end
            disconnect(connection: retired) if retired
            retired
          end

          private

          def pooled_connection(connections:, name:, config:, **)
            retired = nil
            connection = @publication_lock.synchronize do
              next unless @connections.get.equal?(connections) && Legion::MCP::Client::ServerRegistry.servers[name] == config

              previous = connections[name]
              if previous && (previous.transport_type != config[:transport].to_sym ||
                              previous.config != config.except(:registered_at, :source, :transport))
                retired = connections.delete(name)
                Legion::MCP::Client::ServerRegistry.withdraw_tools(server: name)
              end
              connections.compute_if_absent(name) do
                Legion::MCP::Client::Connection.new(name: name, **config.except(:registered_at, :source))
              end
            end
            disconnect(connection: retired) if retired
            connection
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
              publish_catalog(connections: connections, config: config, connection: connection, tools: tools)
            rescue Legion::MCP::Client::ConnectionError, IOError, SystemCallError, Timeout::Error => e
              handle_exception(e, level: :warn, operation: "legion.mcp.client.pool.#{action}", server: name)
              break [] unless @connections.get.equal?(connections)

              # A failed forced refresh does not invalidate an existing connection's cache.
              @publication_lock.synchronize do
                next unless connections[name].equal?(connection) && Legion::MCP::Client::ServerRegistry.servers[name] == config

                Legion::MCP::Client::ServerRegistry.mark_unhealthy(name) unless force_refresh && connection&.connected?
              end
              []
            end
          end

          def publish_catalog(connections:, config:, connection:, tools:, **)
            server = connection.name
            @publication_lock.synchronize do
              return [] unless @connections.get.equal?(connections) && connections[server].equal?(connection)
              return [] unless Legion::MCP::Client::ServerRegistry.servers[server] == config && connection.current_catalog?(tools: tools)

              entries = tools.map { |tool| Legion::MCP::Client::ServerRegistry.register_tool(server: server, tool: tool) }
              Legion::MCP::Client::ServerRegistry.withdraw_tools(server: server, except: entries.map { |entry| entry[:name].to_s })
              entries
            end
          end

          def disconnect(connection:, **)
            connection.disconnect
          rescue Legion::MCP::Client::ConnectionError, IOError, SystemCallError, Timeout::Error => e
            handle_exception(e, level: :warn, operation: 'legion.mcp.client.pool.reset!')
          end
        end
      end
    end
  end
end
