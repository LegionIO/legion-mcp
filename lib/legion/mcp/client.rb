# frozen_string_literal: true

module Legion
  module MCP
    module Client
      extend Legion::Logging::Helper

      module_function

      def boot
        log.debug('[mcp][client] action=boot')
        servers = Legion::Settings.dig(:mcp, :servers)
        return unless servers.is_a?(Hash) && servers.any?

        Legion::MCP::Client::ServerRegistry.load_from_settings(servers)
        log.info("MCP Client: #{servers.length} servers registered")
      end

      def shutdown
        log.debug('[mcp][client] action=shutdown')
        Legion::MCP::Client::ServerRegistry.reset!
        Legion::MCP::Client::Pool.reset!
      end

      def register(name, **config)
        log.debug("[mcp][client] action=register server=#{name}")
        Legion::MCP::Client::Pool.register(name, **config)
      end

      def deregister(name, **)
        log.debug("[mcp][client] action=deregister server=#{name}")
        removed = Legion::MCP::Client::ServerRegistry.deregister(name)
        Legion::MCP::Client::Pool.deregister(name)
        removed
      end
    end
  end
end

require 'legion/mcp/client/server_registry'
require 'legion/mcp/client/connection'
require 'legion/mcp/client/pool'
