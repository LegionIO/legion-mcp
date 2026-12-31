# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp'

RSpec.describe Legion::MCP::Server do
  before(:each) { Legion::MCP::Observer.reset! }

  describe 'SDK completion instrumentation' do
    let(:handler) do
      Class.new do
        def self.tool_name = 'legion_probe'
        def self.description = 'Return the requested work outcome'
        def self.input_schema = { properties: { intent: { type: 'string' } }, required: ['intent'] }
        def self.call(intent:, **) = { results: { success: intent == 'complete' } }
      end
    end

    def invoke(server:, arguments:)
      params = { name: handler.tool_name, arguments: arguments }
      request = Legion::JSON.dump({ jsonrpc: '2.0', id: 1, method: 'tools/call', params: params })
      Legion::JSON.load(server.handle_json(request)).fetch(:result)
    end

    it 'keeps an existing request wrapper and installs observation only once across builds' do
      config = ::MCP.configuration
      previous = config.around_request
      events = []
      config.around_request = lambda do |data, &request|
        events << data[:method]
        request.call
      end
      tool = Legion::MCP::ToolAdapter.from_legion_tool(handler)
      allow(described_class).to receive(:tool_registry).and_return([tool])
      described_class.build
      host = described_class.build
      expect(invoke(server: host, arguments: { intent: 'fail' })[:isError]).to be(true)
      expect(events).to eq(['tools/call'])
      expect(Legion::MCP::Observer.recent.map { |entry| entry[:success] }).to eq([false])
    ensure
      config.around_request = previous if config
    end

    it 'records returned errors once in the host and request-local SDK, preserving validation errors and later successes' do
      tool = Legion::MCP::ToolAdapter.from_legion_tool(handler)
      allow(described_class).to receive(:tool_registry).and_return([tool])
      allow(Legion::MCP::Observer).to receive(:record_intent_with_result)
      allow(Legion::MCP::Audit).to receive(:emit_tool_call)
      host = described_class.build
      local = MCP::Server.new(name: 'legion', version: Legion::MCP::VERSION, tools: [tool])
      [host, local].each do |server|
        expect(invoke(server: server, arguments: { intent: 'fail' })[:isError]).to be(true)
        expect(invoke(server: server, arguments: {})[:isError]).to be(true)
        expect(invoke(server: server, arguments: { intent: 'complete' })[:isError]).to be(false)
      end

      expect(Legion::MCP::Observer.recent.map { |entry| entry.values_at(:success, :error) }).to eq(
        [[false, :tool_error], [false, :missing_required_arguments], [true, nil]] * 2
      )
      expect(Legion::MCP::Observer).to have_received(:record_intent_with_result).with(
        hash_including(intent: 'fail', success: false)
      ).twice
      expect(Legion::MCP::Audit).to have_received(:emit_tool_call).with(hash_including(status: :error)).twice
    end
  end

  describe '.wire_observer' do
    context 'when method is tools/call with a tool_name' do
      let(:data) do
        {
          method:         'tools/call',
          tool_name:      'legion.run_task',
          tool_arguments: { task: 'http.request.get', params: {} },
          duration:       0.123,
          error:          nil,
          client:         nil
        }
      end

      it 'calls Observer.record for tools/call events' do
        expect(Legion::MCP::Observer).to receive(:record).with(
          tool_name:   'legion.run_task',
          duration_ms: 123,
          success:     true,
          params_keys: %i[task params],
          error:       nil
        )
        described_class.wire_observer(data)
      end

      it 'records an entry in the observer' do
        described_class.wire_observer(data)
        stats = Legion::MCP::Observer.tool_stats('legion.run_task')
        expect(stats[:call_count]).to eq(1)
      end

      it 'converts duration float (seconds) to integer milliseconds' do
        described_class.wire_observer(data)
        entry = Legion::MCP::Observer.recent(1).last
        expect(entry[:duration_ms]).to eq(123)
      end

      it 'extracts param keys from tool_arguments' do
        described_class.wire_observer(data)
        entry = Legion::MCP::Observer.recent(1).last
        expect(entry[:params_keys]).to contain_exactly(:task, :params)
      end

      it 'marks success true when error is nil' do
        described_class.wire_observer(data)
        entry = Legion::MCP::Observer.recent(1).last
        expect(entry[:success]).to be true
      end
    end

    it 'records cancelled and unfinished calls as failures' do
      { cancelled: true, tool_returned: false }.each do |marker, value|
        described_class.wire_observer(method: 'tools/call', tool_name: 'legion_probe', tool_arguments: {}, marker => value)
      end
      expect(Legion::MCP::Observer.recent.map { |entry| entry.values_at(:success, :error) }).to eq(
        [[false, :cancelled], [false, :incomplete]]
      )
    end

    context 'when error is present' do
      let(:data) do
        {
          method:         'tools/call',
          tool_name:      'legion.run_task',
          tool_arguments: {},
          duration:       0.05,
          error:          'Something went wrong',
          client:         nil
        }
      end

      it 'records failure when error is present' do
        described_class.wire_observer(data)
        stats = Legion::MCP::Observer.tool_stats('legion.run_task')
        expect(stats[:failure_count]).to eq(1)
      end

      it 'marks success false when error is present' do
        described_class.wire_observer(data)
        entry = Legion::MCP::Observer.recent(1).last
        expect(entry[:success]).to be false
      end
    end

    context 'when method is not tools/call' do
      let(:data) do
        {
          method:         'tools/list',
          tool_name:      nil,
          tool_arguments: {},
          duration:       0.001,
          error:          nil,
          client:         nil
        }
      end

      it 'ignores non-tools/call methods' do
        described_class.wire_observer(data)
        expect(Legion::MCP::Observer.all_tool_stats).to be_empty
      end
    end

    context 'when tool_name is nil' do
      let(:data) do
        {
          method:         'tools/call',
          tool_name:      nil,
          tool_arguments: {},
          duration:       0.001,
          error:          nil,
          client:         nil
        }
      end

      it 'ignores calls without a tool_name' do
        described_class.wire_observer(data)
        expect(Legion::MCP::Observer.all_tool_stats).to be_empty
      end
    end

    context 'with non-hash tool_arguments' do
      let(:data) do
        {
          method:         'tools/call',
          tool_name:      'legion.get_status',
          tool_arguments: nil,
          duration:       0.01,
          error:          nil,
          client:         nil
        }
      end

      it 'uses empty array for params_keys when tool_arguments has no keys' do
        described_class.wire_observer(data)
        entry = Legion::MCP::Observer.recent(1).last
        expect(entry[:params_keys]).to eq([])
      end
    end

    it 'rounds fractional milliseconds down to integer' do
      data = {
        method:         'tools/call',
        tool_name:      'legion.list_tasks',
        tool_arguments: {},
        duration:       0.0019,
        error:          nil,
        client:         nil
      }
      described_class.wire_observer(data)
      entry = Legion::MCP::Observer.recent(1).last
      expect(entry[:duration_ms]).to eq(1)
    end
  end
end
