# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'stringio'
require 'timeout'

RSpec.describe Legion::MCP::Client::Connection do
  let(:logger) { spy('logger') }

  before do
    allow_any_instance_of(described_class).to receive(:log).and_return(logger)
  end

  describe '#initialize' do
    it 'creates a stdio connection' do
      conn = described_class.new(
        name: 'test-server',
        transport: :stdio,
        command: 'echo hello'
      )
      expect(conn.name).to eq('test-server')
      expect(conn.transport_type).to eq(:stdio)
      expect(conn.connected?).to be(false)
    end

    it 'creates an HTTP connection' do
      conn = described_class.new(
        name: 'test-http',
        transport: :http,
        url: 'http://localhost:8080/mcp'
      )
      expect(conn.name).to eq('test-http')
      expect(conn.transport_type).to eq(:http)
      expect(conn.connected?).to be(false)
    end
  end

  describe '#connected?' do
    it 'returns false before connect is called' do
      conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
      expect(conn.connected?).to be(false)
    end
  end

  it 'uses the SDK stdio handshake, tools/list and tools/call over pipes without starting a process' do
    reader, input = IO.pipe
    output, writer = IO.pipe
    log_pipe = StringIO.new
    methods = []
    peer = Thread.new do
      reader.each_line do |line|
        request = Legion::JSON.load(line)
        methods << request[:method]
        next unless request.key?(:id)

        reply = { jsonrpc: '2.0', id: request.fetch(:id) }
        case request.fetch(:method)
        when 'server/discover'
          reply[:error] = { code: -32_601, message: 'Legacy fixture' }
        when 'initialize'
          reply[:result] = { protocolVersion: request.dig(:params, :protocolVersion), capabilities: { tools: {} },
                             serverInfo: { name: 'fixture', version: '1' } }
        when 'tools/list'
          reply[:result] = { tools: [{ name: 'ping', description: 'Local fixture', inputSchema: { type: 'object' } }] }
        when 'tools/call'
          reply[:result] = { content: [{ type: 'text', text: request.dig(:params, :name) }] }
          if request.dig(:params, :name) == 'failed'
            reply[:result].merge!(structuredContent: { success: false }, _meta: { trace: 'fixture' })
          end
        else
          raise 'Unexpected SDK operation'
        end
        writer.puts(Legion::JSON.dump(reply))
        writer.flush
      end
    end
    allow(Open3).to receive(:popen3).and_return([input, output, log_pipe, peer])
    connection = described_class.new(name: 'sdk', transport: :stdio, command: 'fixture')
    Timeout.timeout(5) do
      expect(connection.tools).to contain_exactly(hash_including(name: 'ping', description: 'Local fixture'))
      expect(connection.tools.first[:input_schema]).to eq('type' => 'object')
      expect(connection.call_tool(name: 'ping')).to eq(content: [{ 'type' => 'text', 'text' => 'ping' }], error: false)
      failed = connection.call_tool(name: 'failed')
      expect(failed).to include(content: [{ 'type' => 'text', 'text' => 'failed' }], error: true,
                                structuredContent: { 'success' => false }, _meta: { 'trace' => 'fixture' })
      expect(Legion::MCP::ToolResult.response(result: failed).to_h).to include(isError: true, structuredContent: { 'success' => false })
      connection.disconnect
      peer.value
    end
    expect(methods.reject { |event| event == 'server/discover' }).to eq(%w[initialize notifications/initialized tools/list tools/call tools/call])
    expect(input).to be_closed
    expect(output).to be_closed
    expect(connection).not_to be_connected
  ensure
    [input, output, writer, reader, log_pipe].compact.each { |pipe| pipe.close unless pipe.closed? }
    peer&.join(2)
  end

  describe '#connect' do
    it 'raises ArgumentError for unknown transport type' do
      conn = described_class.new(name: 'test', transport: :unknown)
      expect { conn.connect }.to raise_error(ArgumentError, /Unknown transport/)
    end

    it 'raises ArgumentError when stdio transport lacks command' do
      conn = described_class.new(name: 'test', transport: :stdio)
      expect { conn.connect }.to raise_error(ArgumentError, /command/)
    end

    it 'raises ArgumentError when http transport lacks url' do
      conn = described_class.new(name: 'test', transport: :http)
      expect { conn.connect }.to raise_error(ArgumentError, /url/)
    end

    context 'with stdio transport' do
      let(:mock_transport) { instance_double(MCP::Client::Stdio, close: nil) }
      let(:mock_client) { instance_double(MCP::Client, connect: nil) }
      let(:mcp_tool) do
        MCP::Client::Tool.new(name: 'echo', description: 'echo tool', input_schema: {})
      end

      before do
        allow(MCP::Client::Stdio).to receive(:new).and_return(mock_transport)
        allow(MCP::Client).to receive(:new).and_return(mock_client)
        allow(mock_client).to receive(:tools).and_return([mcp_tool])
      end

      it 'creates an MCP::Client::Stdio transport and verifies via tools/list' do
        conn = described_class.new(name: 'test', transport: :stdio, command: 'npx some-server')
        expect(mock_client).to receive(:connect).once.ordered
        expect(mock_client).to receive(:tools).once.ordered.and_return([mcp_tool])
        conn.connect

        expect(MCP::Client::Stdio).to have_received(:new).with(command: 'npx', args: ['some-server'])
        expect(MCP::Client).to have_received(:new).with(transport: mock_transport)
        expect(conn.connected?).to be(true)
      end

      it 'remains disconnected when handshake fails' do
        allow(mock_client).to receive(:tools).and_raise(
          MCP::Client::ServerError.new('handshake fail', code: -1)
        )
        conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
        expect { conn.connect }.to raise_error(Legion::MCP::Client::ConnectionError, /handshake/)
        expect(conn.connected?).to be(false)
        expect(mock_transport).to have_received(:close).once
      end
    end

    context 'with http transport' do
      let(:mock_transport) { instance_double(MCP::Client::HTTP) }
      let(:mock_client) { instance_double(MCP::Client, connect: nil) }

      before do
        allow(MCP::Client::HTTP).to receive(:new).and_return(mock_transport)
        allow(MCP::Client).to receive(:new).and_return(mock_client)
        allow(mock_client).to receive(:tools).and_return([])
      end

      it 'creates an MCP::Client::HTTP transport and verifies via tools/list' do
        conn = described_class.new(name: 'test', transport: :http, url: 'http://localhost:8080/mcp')
        conn.connect

        expect(MCP::Client::HTTP).to have_received(:new).with(url: 'http://localhost:8080/mcp', headers: {})
        expect(conn.connected?).to be(true)
      end

      it 'passes auth header when configured' do
        conn = described_class.new(
          name: 'test',
          transport: :http,
          url: 'http://localhost:8080/mcp',
          auth: 'Bearer tok123'
        )
        conn.connect

        expect(MCP::Client::HTTP).to have_received(:new).with(
          url: 'http://localhost:8080/mcp',
          headers: { 'Authorization' => 'Bearer tok123' }
        )
      end
    end
  end

  describe '#disconnect' do
    let(:mock_transport) { instance_double(MCP::Client::Stdio, close: nil) }
    let(:mock_client) { instance_double(MCP::Client, connect: nil) }

    before do
      allow(MCP::Client::Stdio).to receive(:new).and_return(mock_transport)
      allow(MCP::Client).to receive(:new).and_return(mock_client)
      allow(mock_client).to receive(:tools).and_return([])
    end

    it 'closes the transport and resets state' do
      conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect
      expect(conn.connected?).to be(true)

      conn.disconnect
      expect(conn.connected?).to be(false)
      expect(mock_transport).to have_received(:close)
    end
  end

  describe '#tools' do
    let(:mock_transport) { instance_double(MCP::Client::Stdio, close: nil) }
    let(:mock_client) { instance_double(MCP::Client, connect: nil) }
    let(:mcp_tool) do
      MCP::Client::Tool.new(name: 'list_files', description: 'List files', input_schema: {})
    end

    before do
      allow(MCP::Client::Stdio).to receive(:new).and_return(mock_transport)
      allow(MCP::Client).to receive(:new).and_return(mock_client)
      allow(mock_client).to receive(:tools).and_return([mcp_tool])
    end

    let(:connection) { described_class.new(name: 'test', transport: :stdio, command: %w[fixture --local]) }

    it 'performs one handshake and listing on a cold read, including an empty result' do
      allow(mock_client).to receive(:tools).and_return([])
      expect(connection.tools).to eq([])
      expect(connection.tools).to eq([])
      connection.connect
      expect(connection).to be_connected
      expect(mock_client).to have_received(:connect).once
      expect(mock_client).to have_received(:tools).once
    end

    it 'allows a reentrant reader during discovery without a second connection' do
      allow(mock_client).to receive(:connect) { expect(connection.tools).to eq([]) }
      expect(connection.tools.first[:name]).to eq('list_files')
      expect(MCP::Client).to have_received(:new).once
      expect(mock_client).to have_received(:tools).once
    end

    it 'keeps the original command and retries after an interrupted handshake' do
      allow(mock_client).to receive(:connect).and_raise(Timeout::Error)
      allow(mock_transport).to receive(:close).and_raise(IOError, 'transport closed')
      expect { connection.tools }.to raise_error(Timeout::Error)
      expect(connection).not_to be_connected
      expect(mock_transport).to have_received(:close).once
      allow(mock_client).to receive(:connect)
      expect(connection.tools.first[:name]).to eq('list_files')
      expect(MCP::Client::Stdio).to have_received(:new).with(command: 'fixture', args: ['--local']).twice
      expect(connection.config[:command]).to eq(%w[fixture --local])
    end

    it 'keeps a verified snapshot when a refresh fails and permits another refresh' do
      saved = connection.tools
      allow(mock_client).to receive(:tools).and_raise(MCP::Client::RequestHandlerError.new('offline', {}))
      expect { connection.tools(force_refresh: true) }.to raise_error(Legion::MCP::Client::ConnectionError, /offline/)
      expect(connection.tools).to eq(saved)
      allow(mock_client).to receive(:tools).and_return([])
      expect(connection.tools(force_refresh: true)).to eq([])
      expect(connection.tools).to eq([])
      expect(mock_client).to have_received(:connect).once
    end

    it 'discards a handshake that finished after disconnect without starting a list' do
      entered = Queue.new
      release = Queue.new
      allow(mock_client).to receive(:connect) do
        entered << true
        release.pop
      end
      worker = Thread.new { connection.tools }
      expect(entered.pop(timeout: 2)).to be(true)
      Timeout.timeout(2) do
        connection.disconnect
        expect(connection).not_to be_connected
      end
      release << true
      expect(worker.value).to eq([])
      expect(mock_client).not_to have_received(:tools)
      expect(mock_transport).to have_received(:close).once
      expect(connection).not_to be_connected
    ensure
      release&.push(true)
      worker&.join(2)
    end

    it 'serves even an expired snapshot during refresh and never blocks or duplicates the listing' do
      Legion::Settings[:mcp][:tool_cache_ttl] = 0
      saved = connection.tools
      entered = Queue.new
      release = Queue.new
      allow(mock_client).to receive(:tools) do
        entered << true
        release.pop
        []
      end
      worker = Thread.new { connection.tools(force_refresh: true) }
      expect(entered.pop(timeout: 2)).to be(true)
      Timeout.timeout(2) do
        expect(connection.tools).to eq(saved)
        expect(connection.tools(force_refresh: true)).to eq(saved)
        expect { connection.call_tool(name: 'sample') }.to raise_error(Legion::MCP::Client::ConnectionError, /busy/)
      end
      expect(MCP::Client::Stdio).to have_received(:new).once
      expect(mock_client).to have_received(:tools).twice
      release << true
      expect(worker.value).to eq([])
    ensure
      release&.push(true)
      worker&.join(2)
    end

    [true, false].each do |cold|
      it "discards a late #{cold ? 'cold listing' : 'refresh'} after disconnect and reconnect" do
        replacement = instance_double(MCP::Client, connect: nil, tools: [])
        replacement_transport = instance_double(MCP::Client::Stdio, close: nil)
        allow(MCP::Client::Stdio).to receive(:new).and_return(mock_transport, replacement_transport)
        allow(MCP::Client).to receive(:new).and_return(mock_client, replacement)
        connection.connect unless cold
        entered = Queue.new
        release = Queue.new
        allow(mock_client).to receive(:tools) do
          entered << true
          release.pop
          [mcp_tool]
        end
        worker = Thread.new { connection.tools(force_refresh: true) }
        expect(entered.pop(timeout: 2)).to be(true)
        Timeout.timeout(2) do
          expect(connection.connected?).to be(!cold)
          connection.disconnect
          expect(mock_transport).to have_received(:close).once
          expect(connection).not_to be_connected
          expect(connection.tools).to eq([])
        end
        release << true
        expect(worker.value).to eq([])
        expect(connection.tools).to eq([])
        expect(connection).to be_connected
        expect(mock_transport).to have_received(:close).once
        expect(replacement_transport).not_to have_received(:close)
        expect(replacement).to have_received(:tools).once
        connection.disconnect
        expect(replacement_transport).to have_received(:close).once
      ensure
        release&.push(true)
        worker&.join(2)
      end
    end

    it 'returns tools from the remote server' do
      conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect
      tools = conn.tools
      expect(tools.size).to eq(1)
      expect(tools.first[:name]).to eq('list_files')
      expect(tools.first[:description]).to eq('List files')
    end

    it 'caches tools with TTL' do
      conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect
      conn.tools
      conn.tools # second call should use cache
      # connect calls tools once for verify, tools() does not call again due to cache
      expect(mock_client).to have_received(:tools).once
    end

    it 'refreshes cache when forced' do
      conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect
      conn.tools
      conn.tools(force_refresh: true)
      # once for verify_connection!, once for force_refresh
      expect(mock_client).to have_received(:tools).twice
    end
  end

  describe '#call_tool' do
    let(:mock_transport) { instance_double(MCP::Client::Stdio, close: nil) }
    let(:mock_client) { instance_double(MCP::Client, connect: nil) }

    before do
      allow(MCP::Client::Stdio).to receive(:new).and_return(mock_transport)
      allow(MCP::Client).to receive(:new).and_return(mock_client)
      allow(mock_client).to receive(:tools).and_return([])
    end

    it 'executes a tool and returns result' do
      allow(mock_client).to receive(:call_tool).and_return(
        { 'result' => { 'content' => [{ 'type' => 'text', 'text' => '["file1.rb"]' }], 'isError' => false } }
      )

      conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect
      result = conn.call_tool(name: 'list_files', arguments: { path: '.' })
      expect(result[:content]).to eq([{ 'type' => 'text', 'text' => '["file1.rb"]' }])
      expect(result[:error]).to be(false)
    end

    it 'returns error payload when server returns a tool error' do
      allow(mock_client).to receive(:call_tool).and_raise(
        MCP::Client::ServerError.new('tool not found', code: -32_601)
      )

      conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect
      result = conn.call_tool(name: 'missing_tool', arguments: {})
      expect(result[:error]).to be(true)
      expect(result[:content].first[:text]).to include('tool not found')
    end

    it 'raises ConnectionError on transport failure' do
      allow(mock_client).to receive(:call_tool).and_raise(
        MCP::Client::RequestHandlerError.new('pipe broken', {})
      )

      conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect
      expect { conn.call_tool(name: 'list_files', arguments: {}) }
        .to raise_error(Legion::MCP::Client::ConnectionError, /pipe broken/)
    end

    it 'logs tool call start and completion' do
      allow(mock_client).to receive(:call_tool).and_return(
        { 'result' => { 'content' => [{ 'type' => 'text', 'text' => 'ok' }] } }
      )

      conn = described_class.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect
      conn.call_tool(name: 'list_files', arguments: { path: '.' })

      expect(logger).to have_received(:info).with(include('[mcp] client.tool_call.start', 'tool_name="list_files"'))
      expect(logger).to have_received(:info).with(include('[mcp] client.tool_call.complete', 'tool_name="list_files"'))
    end
  end
end
