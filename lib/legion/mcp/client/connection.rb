# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'concurrent/utility/monotonic_time'
require 'legion/logging/helper'
require 'legion/mcp/tracing_context'
require 'legion/mcp/utils'
require 'legion/mcp/tool_result'
require 'mcp'
require 'securerandom'
require 'shellwords'
require 'timeout'

module Legion
  module MCP
    module Client
      class Connection # rubocop:disable Metrics/ClassLength
        include Legion::Logging::Helper

        attr_reader :name, :transport_type, :config

        Snapshot = ::Data.define(:session, :tools, :expires_at, :pending, :verifying)
        Session = Struct.new(:client, :transport, :headers, keyword_init: true)
        SDK_ERRORS = [::MCP::Client::ServerError, ::MCP::Client::RequestHandlerError,
                      ::MCP::Client::ValidationError, ::MCP::Client::PaginationLimitError].freeze
        private_constant :Snapshot, :Session, :SDK_ERRORS

        def initialize(name:, transport:, **config)
          @name = name
          @transport_type = transport.to_sym
          @config = config
          @state = Concurrent::AtomicReference.new(disconnected)
        end

        def connected?
          !@state.get.session.nil?
        end

        def connect
          current = @state.get
          return if current.session

          ready = current.pending ? current : refresh(snapshot: current)
          raise Legion::MCP::Client::ConnectionError, "Connection unavailable for #{@name}" unless ready.session

          log.info("[mcp] client.connect.complete connection=#{@name} transport=#{@transport_type}")
        end

        def disconnect
          log.debug("[mcp][client] action=disconnect connection=#{@name}")
          previous = @state.get_and_set(disconnected)
          session = previous.session || previous.verifying
          close_session(session: session) if session
        end

        def tools(force_refresh: false, **)
          current = @state.get
          return current.tools if current.pending || (!force_refresh && current.expires_at > Concurrent.monotonic_time)

          refresh(snapshot: current).tools
        end

        # The pool publishes only the connection's last complete immutable catalog.
        def current_catalog?(tools:, **)
          @state.get.tools.equal?(tools)
        end

        def call_tool(name:, arguments: {}, context: {}, **)
          exchange_id = Legion::MCP::TracingContext.generate_exchange_id

          log.info("[mcp] client.tool_call.start #{Legion::MCP::Utils.format_fields(
            connection: @name, transport: @transport_type, tool_name: name,
            exchange_id: exchange_id, trace_id: context[:trace_id],
            arguments: Legion::MCP::Utils.summarize_params(arguments)
          )}")

          start_time = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          result = with_session do |session|
            execute_tool_call(session: session, name: name, arguments: arguments, context: context)
          end
          elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - start_time) * 1000).round(1)

          log.info("[mcp] client.tool_call.complete #{Legion::MCP::Utils.format_fields(
            connection: @name, transport: @transport_type, tool_name: name,
            exchange_id: exchange_id, duration_ms: elapsed,
            result: Legion::MCP::Utils.summarize_result(result)
          )}")

          emit_client_audit(tool_name: name, arguments: arguments, result: result,
                            context: context, exchange_id: exchange_id, duration_ms: elapsed)

          result
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'legion.mcp.client.connection.call_tool')
          raise
        end

        private

        def disconnected
          Snapshot.new(session: nil, tools: [].freeze, expires_at: 0, pending: false, verifying: nil)
        end

        # Publish a whole verified snapshot. An operation superseded by disconnect
        # cannot restore the old transport or overwrite a later connection.
        def refresh(snapshot:)
          pending = snapshot.with(pending: true)
          return @state.get unless @state.compare_and_set(snapshot, pending)

          begin
            pending = begin_verification(snapshot: pending) unless snapshot.session
            return disconnected unless pending && @state.get.equal?(pending)

            session = pending.session || pending.verifying
            tools = session.client.tools.map do |tool|
              { name: tool.name, description: tool.description, input_schema: tool.input_schema }.freeze
            end.freeze
            ready = snapshot.with(session: session, tools: tools, expires_at: Concurrent.monotonic_time + Legion::Settings[:mcp][:tool_cache_ttl])
            @state.compare_and_set(pending, ready) ? ready : disconnected
          rescue *SDK_ERRORS => e
            action = snapshot.session ? 'tool listing' : 'handshake'
            raise Legion::MCP::Client::ConnectionError, "MCP #{action} failed for #{@name}: #{e.message}"
          ensure
            restore_unpublished(pending: pending, snapshot: snapshot)
          end
        end

        def restore_unpublished(pending:, snapshot:)
          return unless pending && @state.compare_and_set(pending, snapshot)

          discard(session: pending.verifying) if pending.verifying
        end

        # Disconnect can close a blocked first list without exposing an unverified client.
        def begin_verification(snapshot:)
          session = open_session
          verifying = snapshot.with(verifying: session)
          return verifying if @state.compare_and_set(snapshot, verifying)

          discard(session: session)
          nil
        end

        def open_session
          log.debug("[mcp] client.connect.start connection=#{@name} transport=#{@transport_type}")
          session = Session.new
          session.transport = case @transport_type
                              when :stdio then stdio_transport
                              when :http, :streamable_http then http_transport(session: session)
                              else raise ArgumentError, "Unknown transport: #{@transport_type}"
                              end
          session.client = ::MCP::Client.new(transport: session.transport)
          session.client.connect
          ready = session.freeze
        ensure
          discard(session: session) if session&.transport && !ready
        end

        def stdio_transport
          command = @config[:command]
          raise ArgumentError, 'stdio transport requires a :command config key' unless command

          parts = command.is_a?(Array) ? command : Shellwords.split(command)
          ::MCP::Client::Stdio.new(command: parts.first, args: parts.drop(1))
        end

        def http_transport(session:)
          url = @config[:url]
          raise ArgumentError, 'http transport requires a :url config key' unless url

          headers = (@config[:headers] || {}).dup
          headers['Authorization'] ||= @config[:auth] if @config[:auth]
          ::MCP::Client::HTTP.new(url: url, headers: headers) { |http| session.headers = http.headers }
        end

        def close_session(session:)
          session.transport.close
        rescue StandardError => e
          # Faraday is optional and loaded lazily by the HTTP transport.
          raise unless SDK_ERRORS.any? { |error| e.is_a?(error) } || (defined?(::Faraday::Error) && e.is_a?(::Faraday::Error))

          raise Legion::MCP::Client::ConnectionError, "MCP disconnect failed for #{@name}: #{e.message}"
        end

        def discard(session:)
          close_session(session: session)
        rescue Legion::MCP::Client::ConnectionError, IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :warn, operation: 'mcp.client.connection.discard')
        end

        def with_session(&)
          current = @state.get
          current = refresh(snapshot: current) unless current.session || current.pending
          raise Legion::MCP::Client::ConnectionError, "Connection unavailable for #{@name}" unless current.session

          active = current.with(pending: true)
          return with_temporary_session(current: current, &) if current.pending || !@state.compare_and_set(current, active)

          begin
            result = yield current.session
            ensure_current!(session: current.session)
            result
          ensure
            @state.compare_and_set(active, current)
          end
        end

        # Stdio has one response reader. Never start another process, wait
        # behind discovery or let overlapping calls read each other's frames.
        def with_temporary_session(current:)
          ensure_current!(session: current.session)
          raise Legion::MCP::Client::ConnectionError, "Stdio connection busy for #{@name}" if @transport_type == :stdio

          temporary = open_session
          ensure_current!(session: current.session)
          result = yield temporary
          ensure_current!(session: current.session)
          result
        ensure
          discard(session: temporary) if temporary
        end

        def ensure_current!(session:)
          return if @state.get.session.equal?(session)

          raise Legion::MCP::Client::ConnectionError, "Connection changed for #{@name}"
        end

        def trace_headers(context:)
          headers = {}
          if context[:trace_id]
            headers['x-legion-trace-id'] = context[:trace_id]
            headers['traceparent'] = "00-#{context[:trace_id]}-#{SecureRandom.hex(8)}-01"
          end
          headers['x-legion-conversation-id'] = context[:conversation_id] if context[:conversation_id]
          headers
        end

        def execute_tool_call(session:, name:, arguments:, context:)
          if session.headers
            trace = trace_headers(context: context)
            previous = trace.keys.to_h { |key| [key, session.headers[key]] }
            session.headers.update(trace)
          end

          response = session.client.call_tool(name: name, arguments: arguments)
          result = response.is_a?(Hash) ? response['result'] || response : response

          Legion::MCP::ToolResult.remote_result(result: result)
        rescue ::MCP::Client::ServerError => e
          handle_exception(e, level: :warn, operation: 'legion.mcp.client.connection.execute_tool_call')
          { content: [{ type: 'text', text: e.message }], error: true }
        rescue ::MCP::Client::RequestHandlerError => e
          raise Legion::MCP::Client::ConnectionError, "Tool call failed on #{@name}: #{e.message}"
        ensure
          previous&.each do |key, value|
            value.nil? ? session.headers.delete(key) : session.headers[key] = value
          end
        end

        def emit_client_audit(event)
          context = event[:context] || {}
          result = event[:result]
          status = result.is_a?(Hash) && result[:error] ? :error : :success

          Legion::MCP::Audit.emit_client_call(
            conversation_id: context[:conversation_id],
            request_id:      context[:request_id],
            exchange_id:     event[:exchange_id],
            tool_name:       event[:tool_name],
            server:          @name,
            transport:       @transport_type,
            arguments:       event[:arguments],
            result:          Legion::MCP::Utils.summarize_result(result),
            status:          status,
            duration_ms:     event[:duration_ms],
            trace_id:        context[:trace_id],
            timestamp:       Time.now.utc.iso8601
          )
        rescue NameError, TypeError, ArgumentError, FrozenError
          raise
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: 'mcp.client.emit_audit')
        end
      end

      class ConnectionError < StandardError; end
    end
  end
end
