# frozen_string_literal: true

require 'concurrent'
require 'mcp'
require 'legion/json'
require 'legion/logging'
require_relative 'mcp/version'

require_relative 'mcp/settings'
require_relative 'mcp/auth'
require_relative 'mcp/tool_governance'
require_relative 'mcp/tools_loader'
require_relative 'mcp/server'
require_relative 'mcp/override_broadcast'
require_relative 'mcp/client'

if defined?(Legion::Transport::Message)
  require_relative 'mcp/transport/exchanges/audit'
  require_relative 'mcp/transport/messages/tool_call_event'
  require_relative 'mcp/transport/messages/client_call_event'
  require_relative 'mcp/transport/messages/governance_event'
end
require_relative 'mcp/audit'
require_relative 'mcp/actors/self_generate_cycle' if defined?(Legion::Extensions::Actors::Every)

module Legion
  module MCP
    @server = Concurrent::AtomicReference.new(Concurrent::IVar.new)

    class << self
      include Legion::Logging::Helper

      def server(**)
        slot = @server.get
        return slot.value! if slot.complete?
        raise ThreadError, 'Recursive MCP server construction' if Thread.current[:legion_mcp_build].equal?(slot)

        build_shared_server(slot: slot)
      rescue StandardError => e
        handle_exception(e, level: :error, operation: 'mcp.server')
        raise
      end

      def server_for(token: nil, identity: nil)
        log.debug { "Authenticating MCP server request token_present=#{!token.to_s.empty?}" }

        identity ||= resolve_identity(token)
        return identity if identity.is_a?(Hash) && identity.key?(:error)

        log.info { "Building identity-scoped MCP server identity=#{identity}" }
        Server.build(identity: identity)
      rescue StandardError => e
        handle_exception(e, level: :error, operation: 'mcp.server_for', token_present: !token.to_s.empty?)
        { error: e.message }
      end

      def reset!(**)
        previous = @server.get_and_set(Concurrent::IVar.new)
        log.info 'Resetting Legion::MCP server cache' if previous.fulfilled?
        nil
      end

      private

      def build_shared_server(slot:, **)
        # IVar claims construction atomically and executes the block outside its lock.
        owner = false
        slot.try_set do
          owner = true
          Thread.current[:legion_mcp_build] = slot
          log.debug 'Building Legion::MCP server'
          Legion::MCP::Server.build(warm_embeddings: false)
        end
        built = slot.value!
        Legion::MCP::Server.populate_embedding_index if owner && @server.get.equal?(slot)
        built
      ensure
        if owner
          Thread.current[:legion_mcp_build] = nil
          slot.fail(ThreadError.new('MCP server construction interrupted')) unless slot.complete?
          @server.compare_and_set(slot, Concurrent::IVar.new) if slot.rejected?
        end
      end

      def resolve_identity(token)
        if Auth.auth_enabled? || (Auth.require_auth? && token)
          auth_result = Auth.authenticate(token)
          return { error: auth_result[:error] } unless auth_result[:authenticated]

          auth_result[:identity]
        else
          Auth.default_identity
        end
      end
    end
  end
end
