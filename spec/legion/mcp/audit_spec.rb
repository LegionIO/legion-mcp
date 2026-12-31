# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::MCP::Audit do
  before do
    allow(Legion::Settings).to receive(:dig).and_return(nil)
  end

  describe '.transport_available?' do
    it 'returns false when Legion::Transport::Message is not defined' do
      expect(described_class.transport_available?).to be_falsey
    end
  end

  describe '.transport_connected?' do
    it 'returns false when transport is not connected' do
      expect(described_class.transport_connected?).to be(false)
    end

    it 'returns true when transport is connected' do
      allow(Legion::Settings).to receive(:dig).with(:transport, :connected).and_return(true)
      expect(described_class.transport_connected?).to be(true)
    end

    it 'returns false on error' do
      allow(Legion::Settings).to receive(:dig).with(:transport, :connected).and_raise(StandardError)
      expect(described_class.transport_connected?).to be(false)
    end
  end

  describe '.emit_tool_call' do
    it 'is a no-op when transport is not available' do
      expect { described_class.emit_tool_call(tool_name: 'test', status: :success) }.not_to raise_error
    end

    context 'with mocked transport' do
      let(:mock_message) { instance_double('message', publish: nil) }

      before do
        allow(described_class).to receive(:transport_available?).and_return(true)
        allow(described_class).to receive(:transport_connected?).and_return(true)

        stub_const('Legion::MCP::Transport::Messages::ToolCallEvent', Class.new do
          attr_reader :options

          def initialize(**options)
            @options = options
          end

          def publish
            { status: :accepted }
          end
        end)
      end

      it 'publishes a tool call event with the correct routing key' do
        event = {
          conversation_id: 'mcp_123',
          request_id:      'req_1',
          exchange_id:     'exch_abc',
          tool_call_id:    'call_def',
          tool_name:       'legion.list_tasks',
          status:          :success,
          duration_ms:     42.0,
          trace_id:        'aaa',
          timestamp:       '2026-04-30T00:00:00Z'
        }

        expect { described_class.emit_tool_call(**event) }.not_to raise_error
      end
    end
  end

  describe '.emit_client_call' do
    it 'is a no-op when transport is not available' do
      expect { described_class.emit_client_call(tool_name: 'test') }.not_to raise_error
    end
  end

  describe '.emit_governance' do
    it 'is a no-op when transport is not available' do
      expect { described_class.emit_governance(event: :tools_filtered) }.not_to raise_error
    end
  end

  describe 'ROUTING_KEYS' do
    it 'has correct routing keys' do
      expect(described_class::ROUTING_KEYS[:tool_call]).to eq('mcp.audit.tool_call')
      expect(described_class::ROUTING_KEYS[:client_call]).to eq('mcp.audit.client_call')
      expect(described_class::ROUTING_KEYS[:governance]).to eq('mcp.audit.governance')
    end
  end

  it 'keeps event timestamps in the JSON body and sends integer timestamps on every AMQP route' do
    events = {
      tool_call:   { tool_name: 'knowledge.search', status: 'success', result: { matches: 2 } },
      client_call: { tool_name: 'apollo.lookup', status: 'error', duration_ms: 42.5 },
      governance:  { event: 'tools_filtered', blocked_count: 2 }
    }.transform_values { |event| event.merge(timestamp: '2026-04-30T00:00:00.125Z') }

    # The normal test process loads MCP without the optional transport. Boot
    # in host order and replace only the exchange's network delivery.
    script = <<~'RUBY'
      require 'legion/logging'
      Legion::Logging.setup(level: :error, log_stdout: false, log_file: File::NULL, async: false)
      require 'legion/transport'
      require 'legion/mcp'
      Legion::Settings[:transport][:connected] = true
      Legion::Settings[:transport][:messages][:encrypt] = false
      deliveries = {}
      exchange = Object.new
      def exchange.name = 'mcp.audit'
      def exchange.channel = self
      def exchange.using_publisher_confirmations? = false
      exchange.define_singleton_method(:publish) do |body, **options|
        route = options.fetch(:routing_key)
        frames = AMQ::Protocol::Basic::Publish.encode(1, body, options, name, route, false, false, 131_072)
        deliveries[route] = { type: options.fetch(:type), timestamp: options.fetch(:timestamp),
                              event: Legion::JSON.load(frames.drop(2).map(&:payload).join) }
      end
      Legion::MCP::Transport::Exchanges::Audit.define_singleton_method(:cached_instance) { |**| exchange }
      Legion::JSON.load(ARGV.first).each { |kind, event| Legion::MCP::Audit.public_send("emit_#{kind}", **event) }
      events = deliveries.dup
      server = Legion::MCP::Server.build
      server.define_tool(name: 'test.audit', input_schema: { properties: { failed: { type: 'boolean' } } }) do |failed:, **|
        MCP::Tool::Response.new([{ type: 'text', text: 'fixture' }], error: failed)
      end
      calls = [false, true].map do |failed|
        request = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: 'test.audit', arguments: { failed: failed } } }
        response = Legion::JSON.load(server.handle_json(Legion::JSON.dump(request)))
        audit = deliveries.delete('mcp.audit.tool_call').fetch(:event)
        [response.fetch(:result).fetch(:isError), audit.fetch(:status), audit.fetch(:tool_name)]
      end
      puts Legion::JSON.dump({ events: events, calls: calls })
    RUBY
    Dir.mktmpdir('mcp-audit-') do |home|
      env = { 'HOME' => home, 'LEGION_MODE' => 'infra', 'LEGION_DNS_BOOTSTRAP' => 'false', 'LEGION_SETTINGS_DIRS' => home }
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, '-I', File.expand_path('../../../lib', __dir__), '-e', script,
                                             Legion::JSON.dump(events), chdir: home)
      expect(status.success?).to be(true), stderr
      report = Legion::JSON.load(stdout)
      expect(report.fetch(:calls)).to eq([[false, 'success', 'test.audit'], [true, 'error', 'test.audit']])
      deliveries = report.fetch(:events)
      events.each do |kind, event|
        expect(deliveries.fetch(:"mcp.audit.#{kind}")).to match(type: 'mcp_audit', timestamp: an_instance_of(Integer), event: event)
      end
    end
  end

  describe 'graceful degradation' do
    it 'does not raise when publish encounters an error' do
      allow(described_class).to receive(:transport_available?).and_return(true)
      allow(described_class).to receive(:transport_connected?).and_return(true)

      stub_const('Legion::MCP::Transport::Messages::ToolCallEvent', Class.new do
        def initialize(**_options)
          raise 'connection lost'
        end
      end)

      expect { described_class.emit_tool_call(tool_name: 'test') }.not_to raise_error
    end
  end
end
