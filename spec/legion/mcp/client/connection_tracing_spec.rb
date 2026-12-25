# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Client connection tracing context' do
  let(:logger) { spy('logger') }
  let(:mock_transport) { instance_double(MCP::Client::Stdio, close: nil) }
  let(:mock_client) { instance_double(MCP::Client, connect: nil) }
  let(:trace_context) do
    {
      conversation_id: 'mcp_test-conv-123',
      request_id:      'req_42',
      trace_id:        'a' * 32
    }
  end

  before do
    allow_any_instance_of(Legion::MCP::Client::Connection).to receive(:log).and_return(logger)
    allow(MCP::Client::Stdio).to receive(:new).and_return(mock_transport)
    allow(MCP::Client).to receive(:new).and_return(mock_client)
    allow(mock_client).to receive(:tools).and_return([])
    allow(mock_client).to receive(:call_tool).and_return(
      { 'result' => { 'content' => [{ 'type' => 'text', 'text' => 'ok' }], 'isError' => false } }
    )
  end

  describe '#call_tool with context' do
    it 'logs exchange_id on start' do
      conn = Legion::MCP::Client::Connection.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect

      conn.call_tool(name: 'some_tool', arguments: {}, context: trace_context)

      expect(logger).to have_received(:info).with(
        include('client.tool_call.start', 'exchange_id=')
      ).at_least(:once)
    end

    it 'generates unique exchange_ids across calls' do
      conn = Legion::MCP::Client::Connection.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect

      logged_lines = []
      allow(logger).to receive(:info) { |msg| logged_lines << msg }

      2.times { conn.call_tool(name: 'some_tool', arguments: {}, context: trace_context) }

      start_lines = logged_lines.select { |l| l.include?('client.tool_call.start') }
      exchange_ids = start_lines.filter_map { |l| l[/exchange_id="(exch_[0-9a-f]+)"/, 1] }

      expect(exchange_ids.uniq.size).to eq(2)
    end

    it 'logs trace_id from context' do
      conn = Legion::MCP::Client::Connection.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect

      conn.call_tool(name: 'some_tool', arguments: {}, context: trace_context)

      expect(logger).to have_received(:info).with(
        include('trace_id=', 'a' * 32)
      ).at_least(:once)
    end

    it 'logs duration_ms on completion' do
      conn = Legion::MCP::Client::Connection.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect

      conn.call_tool(name: 'some_tool', arguments: {}, context: trace_context)

      expect(logger).to have_received(:info).with(include('client.tool_call.complete', 'duration_ms='))
    end

    it 'works without context (backward compatible)' do
      conn = Legion::MCP::Client::Connection.new(name: 'test', transport: :stdio, command: 'echo')
      conn.connect

      result = conn.call_tool(name: 'some_tool', arguments: {})

      expect(result[:error]).to be(false)
    end
  end

  describe 'HTTP trace header injection' do
    let(:mock_http_transport) { instance_double(MCP::Client::HTTP, close: nil) }
    let(:http_headers) { {} }
    let(:sent) { [] }

    before do
      allow(MCP::Client::HTTP).to receive(:new) do |url:, headers:, &configure|
        configure.call(Struct.new(:headers).new(http_headers.merge!(headers)))
        mock_http_transport
      end
      allow(mock_client).to receive(:call_tool) do
        sent << http_headers.dup
        { 'result' => { 'content' => [] } }
      end
    end

    it 'injects trace headers for HTTP transport' do
      conn = Legion::MCP::Client::Connection.new(
        name: 'test-http', transport: :http, url: 'http://localhost:8080/mcp'
      )
      conn.connect

      conn.call_tool(name: 'some_tool', arguments: {}, context: trace_context)

      expect(sent).to contain_exactly(
        hash_including(
          'x-legion-trace-id' => trace_context[:trace_id],
          'x-legion-conversation-id' => trace_context[:conversation_id]
        )
      )
    end

    it 'includes W3C traceparent header' do
      conn = Legion::MCP::Client::Connection.new(
        name: 'test-http', transport: :http, url: 'http://localhost:8080/mcp'
      )
      conn.connect

      conn.call_tool(name: 'some_tool', arguments: {}, context: trace_context)

      expect(sent).to contain_exactly(
        hash_including('traceparent' => match(/\A00-#{'a' * 32}-[0-9a-f]{16}-01\z/))
      )
    end

    it 'skips header injection for stdio transport' do
      conn = Legion::MCP::Client::Connection.new(
        name: 'test-stdio', transport: :stdio, command: 'echo'
      )
      conn.connect

      # Should not raise when calling with context on stdio transport
      result = conn.call_tool(name: 'some_tool', arguments: {}, context: trace_context)
      expect(result[:error]).to be(false)
    end

    it 'does not retain one caller’s trace on later untraced requests' do
      conn = Legion::MCP::Client::Connection.new(
        name: 'test-http', transport: :http, url: 'http://localhost:8080/mcp', headers: { 'X-Fixture' => 'base' }
      )
      conn.connect

      conn.call_tool(name: 'some_tool', arguments: {}, context: trace_context)
      conn.call_tool(name: 'some_tool', arguments: {}, context: {})

      expect(sent.first).to include('x-legion-trace-id' => trace_context[:trace_id])
      expect(sent.last).to eq('X-Fixture' => 'base')
      expect(http_headers).to eq('X-Fixture' => 'base')
    end

    it 'restores headers after an SDK error' do
      conn = Legion::MCP::Client::Connection.new(name: 'test', transport: :http, url: 'http://localhost/mcp')
      allow(mock_client).to receive(:call_tool).and_raise(MCP::Client::RequestHandlerError.new('failed', {}))
      expect { conn.call_tool(name: 'sample', context: trace_context) }.to raise_error(Legion::MCP::Client::ConnectionError)
      expect(http_headers).to be_empty
    end

    it 'confines an overlapping call to one temporary HTTP session and closes it on failure' do
      other = instance_double(MCP::Client, connect: nil)
      transport = instance_double(MCP::Client::HTTP, close: nil)
      channels = []
      allow(MCP::Client::HTTP).to receive(:new) do |url:, headers:, &configure|
        channels << headers
        configure.call(Struct.new(:headers).new(headers))
        channels.size == 1 ? mock_http_transport : transport
      end
      allow(MCP::Client).to receive(:new).and_return(mock_client, other)
      conn = Legion::MCP::Client::Connection.new(name: 'test', transport: :http, url: 'http://localhost/mcp')
      conn.connect
      entered = Queue.new
      release = Queue.new
      allow(mock_client).to receive(:tools) do
        entered << true
        release.pop
        []
      end
      allow(other).to receive(:call_tool) do
        expect(channels.first).to be_empty
        expect(channels.last).to include('x-legion-trace-id' => trace_context[:trace_id])
        raise MCP::Client::RequestHandlerError.new('failed', {})
      end
      worker = Thread.new { conn.tools(force_refresh: true) }
      expect(entered.pop(timeout: 2)).to be(true)
      Timeout.timeout(2) do
        expect { conn.call_tool(name: 'sample', context: trace_context) }.to raise_error(Legion::MCP::Client::ConnectionError)
      end
      expect(other).to have_received(:call_tool).once
      expect(other).to have_received(:connect).once
      expect(mock_client).not_to have_received(:call_tool)
      expect(transport).to have_received(:close).once
      expect(mock_http_transport).not_to have_received(:close)
      expect(channels).to eq([{}, {}])
      release << true
      expect(worker.value).to eq([])
      conn.disconnect
      expect(mock_http_transport).to have_received(:close).once
    ensure
      release&.push(true)
      worker&.join(2)
    end
  end
end
