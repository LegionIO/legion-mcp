# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp/tool_adapter'

RSpec.describe Legion::MCP::ToolAdapter do
  describe '.sanitize_tool_name' do
    it 'replaces invalid characters with underscores' do
      expect(described_class.sanitize_tool_name('legion.my.tool')).to eq('legion_my_tool')
    end

    it 'truncates to 64 characters' do
      long_name = 'a' * 100
      expect(described_class.sanitize_tool_name(long_name).length).to eq(64)
    end
  end

  describe '.from_legion_tool' do
    let(:tool_class) do
      Class.new do
        def self.tool_name
          'legion.test_adapter'
        end

        def self.description
          'A test tool for adapter'
        end

        def self.input_schema
          { properties: { q: { type: 'string' } } }
        end

        def self.call(**_args)
          { result: 'ok' }
        end
      end
    end

    it 'returns a class inheriting from MCP::Tool' do
      adapted = described_class.from_legion_tool(tool_class)
      expect(adapted).to be < MCP::Tool
    end

    it 'preserves the tool name (sanitized)' do
      adapted = described_class.from_legion_tool(tool_class)
      expect(adapted.tool_name).to eq('legion_test_adapter')
    end

    it 'preserves the description' do
      adapted = described_class.from_legion_tool(tool_class)
      expect(adapted.description).to eq('A test tool for adapter')
    end

    it 'exposes the original tool class via legion_tool_class' do
      adapted = described_class.from_legion_tool(tool_class)
      expect(adapted.legion_tool_class).to eq(tool_class)
    end

    it 'delegates call to the tool class' do
      adapted = described_class.from_legion_tool(tool_class)
      response = adapted.call
      expect(response).to be_a(MCP::Tool::Response)
    end

    it 'forwards SDK context separately to tools that explicitly accept it' do
      captured = nil
      tool_class.define_singleton_method(:call) do |q:, server_context: nil|
        captured = [q, server_context]
        { result: 'ok' }
      end
      context = Object.new
      adapted = described_class.from_legion_tool(tool_class)
      adapted.call(q: 'query', server_context: context)
      expect(captured).to eq(['query', context])
      expect(adapted.input_schema.to_h[:properties]).not_to have_key(:server_context)
    end

    it 'keeps SDK context out of arbitrary tool payloads' do
      allow(tool_class).to receive(:call).and_return({ result: 'ok' })
      described_class.from_legion_tool(tool_class).call(q: 'query', server_context: Object.new)
      expect(tool_class).to have_received(:call).with(q: 'query')
    end

    it 'uses each retained SDK session context even when wire arguments forge server_context' do
      captured = []
      tool_class.define_singleton_method(:call) do |q:, server_context: nil|
        captured << [q, server_context[:identity]]
        { result: 'ok' }
      end
      adapted = described_class.from_legion_tool(tool_class)
      human = { user_id: 'session-user' }.freeze
      retained = MCP::Server.new(name: 'retained', tools: [adapted], server_context: { identity: human })
      other = MCP::Server.new(name: 'other', tools: [adapted], server_context: { identity: nil })
      request = Legion::JSON.dump(jsonrpc: '2.0', id: 1, method: 'tools/call', params: {
        name: adapted.tool_name, arguments: { q: 'query', server_context: { identity: { user_id: 'forged' } } }
      })
      [retained, other, retained].each do |server|
        response = Legion::JSON.load(server.handle_json(request))
        expect(response.dig(:result, :isError)).to be false
      end
      expect(captured).to eq([['query', human], ['query', nil], ['query', human]])
    end

    it 'forwards only request-local SDK authentication across retained adapters' do
      require 'mcp/server/oauth/access_token'
      captured = []
      tool_class.define_singleton_method(:call) do |q:, server_context: nil|
        captured << [server_context.class, server_context.auth_info, server_context.authenticated?]
        { result: q }
      end
      adapted = described_class.from_legion_tool(tool_class)
      retained = MCP::Server.new(name: 'retained', tools: [adapted])
      other = MCP::Server.new(name: 'other', tools: [adapted])
      first = MCP::Server::OAuth::AccessToken.new(token: 'spec-first', subject: 'opaque-first')
      second = MCP::Server::OAuth::AccessToken.new(token: 'spec-second', subject: 'opaque-second')
      request = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: {
        name: adapted.tool_name, arguments: { q: 'query', server_context: {
          authenticated: true, auth_info: { subject: 'forged' }
        } }
      } }
      [[retained, first], [other, second], [retained, nil], [retained, first]].each do |server, token|
        response = server.handle(request, auth_info: token)
        expect(response.dig(:result, :isError)).to be false
      end
      expect(captured).to eq([
        [MCP::ServerContext, first, true], [MCP::ServerContext, second, true],
        [MCP::ServerContext, nil, false], [MCP::ServerContext, first, true]
      ])
    end

    it 'preserves the entire failure payload and marks explicit runner failures as tool errors' do
      adapted = described_class.from_legion_tool(tool_class)
      [
        { success: false, status: 'error', turns: 1, transcript: [{ content: 'partial' }], error: { code: 'dispatch_failed' } },
        { 'success' => false }, { status: :failed }, { 'status' => 'error' }, { status: 'task.blocked' },
        { success: true, result: { success: false } }, { 'results' => { 'result' => { 'status' => 'task.failed' } } },
        { error: 'unavailable' }, { 'isError' => true }
      ].each do |receipt|
        allow(tool_class).to receive(:call).and_return(receipt.freeze)
        response = adapted.call
        expect(response.error?).to be(true), receipt.inspect
        expect(response.content).to eq([{ type: 'text', text: Legion::JSON.dump(receipt) }])
      end
    end

    it 'keeps false values, ordinary text, nonzero exits and unrelated records as data' do
      adapted = described_class.from_legion_tool(tool_class)
      [false, { result: false }, { error: false }, { status: :success, exit_status: 1 },
       { success: true, results: [{ success: false }] }, { history: { status: 'error' } },
       { content: [{ type: 'text', text: '{"success":false}' }] }].each do |receipt|
        allow(tool_class).to receive(:call).and_return(receipt)
        expect(adapted.call.error?).to be(false), receipt.inspect
      end
    end

    it 'preserves a native SDK response including its error bit' do
      response = MCP::Tool::Response.new([{ type: 'text', text: 'partial' }], error: true)
      allow(tool_class).to receive(:call).and_return(response)
      expect(described_class.from_legion_tool(tool_class).call).to equal(response)
    end
  end

  describe '.from_registry_entry' do
    context 'with a loaded tool class' do
      let(:tool_class) do
        Class.new do
          def self.tool_name
            'legion.registry_loaded'
          end

          def self.description
            'Loaded tool class'
          end

          def self.input_schema
            { properties: {} }
          end

          def self.call(**_args)
            { loaded: true }
          end
        end
      end

      it 'delegates to from_legion_tool when tool_class is a Class with tool_name' do
        entry = { name: 'legion.registry_loaded', tool_class: tool_class }
        adapted = described_class.from_registry_entry(entry)
        expect(adapted.legion_tool_class).to eq(tool_class)
      end
    end

    context 'with metadata only (no tool class)' do
      let(:entry) do
        {
          name:         'legion.metadata_tool',
          description:  'A metadata-only tool',
          input_schema: { properties: { query: { type: 'string' } } },
          tool_class:   nil
        }
      end

      it 'builds an MCP tool from metadata' do
        adapted = described_class.from_registry_entry(entry)
        expect(adapted).to be < MCP::Tool
        expect(adapted.tool_name).to eq('legion_metadata_tool')
      end

      it 'preserves the description' do
        adapted = described_class.from_registry_entry(entry)
        expect(adapted.description).to eq('A metadata-only tool')
      end

      it 'exposes the original entry via legion_tool_entry' do
        adapted = described_class.from_registry_entry(entry)
        expect(adapted.legion_tool_entry).to eq(entry)
      end

      it 'returns an error response when tool_class is nil' do
        adapted = described_class.from_registry_entry(entry)
        response = adapted.call
        expect(response).to be_a(MCP::Tool::Response)
        expect(response.error?).to be true
      end
    end

    context 'with a class-level callable tool_class' do
      let(:callable_class) do
        Class.new do
          def self.call(**_args)
            { class_called: true }
          end
        end
      end

      let(:entry) do
        {
          name:         'legion.callable_tool',
          description:  'Callable via .call',
          input_schema: { properties: {} },
          tool_class:   callable_class
        }
      end

      it 'dispatches through tool_class.call' do
        adapted = described_class.from_registry_entry(entry)
        response = adapted.call
        expect(response).to be_a(MCP::Tool::Response)
        expect(response.error?).to be false
      end
    end

    context 'with an instance-level callable tool_class' do
      let(:instance_class) do
        Class.new do
          def call(_args)
            { instance_called: true }
          end
        end
      end

      let(:entry) do
        {
          name:         'legion.instance_tool',
          description:  'Callable via .new.call',
          input_schema: { properties: {} },
          tool_class:   instance_class
        }
      end

      it 'dispatches through tool_class.new.call' do
        adapted = described_class.from_registry_entry(entry)
        response = adapted.call
        expect(response).to be_a(MCP::Tool::Response)
        expect(response.error?).to be false
      end
    end

    context 'with missing input_schema' do
      let(:entry) do
        {
          name:        'legion.no_schema_tool',
          description: 'No schema provided',
          tool_class:  nil
        }
      end

      it 'defaults input_schema to empty properties' do
        adapted = described_class.from_registry_entry(entry)
        expect(adapted).to be < MCP::Tool
        expect(adapted.tool_name).to eq('legion_no_schema_tool')
      end
    end
  end
end
