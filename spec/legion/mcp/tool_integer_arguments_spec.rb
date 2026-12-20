# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp'

RSpec.describe 'MCP integer arguments' do
  let(:schema) do
    {
      properties: {
        max_turns: { type: 'integer', minimum: 0, maximum: 10 },
        label: { type: 'string' },
        offset: { type: %w[integer null] },
        seats: { type: 'array', items: { type: 'object', properties: { rank: { type: 'integer' } } } },
        choices: { type: 'array', items: { type: 'integer', enum: [1, 2] } },
        limit: { oneOf: [{ type: 'integer' }, { type: 'string', enum: ['auto'] }] },
        identifier: { anyOf: [{ type: 'integer' }, { type: 'string' }] },
        code: { oneOf: [{ type: 'integer' }, { const: '123' }] },
        active: { type: 'boolean' },
        data: {}
      },
      required: ['label'],
      additionalProperties: false
    }
  end
  let(:received) { [] }
  let(:handler) do
    calls = received
    definition = schema
    Class.new do
      def self.tool_name = 'legion.counter'
      def self.description = 'Record typed arguments'

      define_singleton_method(:input_schema) { definition }
      define_singleton_method(:call) do |server_context: nil, **arguments|
        calls << arguments
        { success: true, error: false }
      end
    end
  end
  let(:tool) { Legion::MCP::ToolAdapter.from_legion_tool(handler) }
  let(:server) { ::MCP::Server.new(name: 'legion', version: Legion::MCP::VERSION, tools: [tool]) }

  def invoke(**arguments)
    request = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: tool.tool_name, arguments: arguments } }
    Legion::JSON.load(server.handle_json(Legion::JSON.dump(request))).fetch(:result)
  end

  it 'passes integer values to the handler and preserves string and untyped fields' do
    result = invoke(label: '2', max_turns: '2', offset: '-3', data: { max_turns: '2' },
                    seats: [{ rank: '1' }], choices: ['1', 2])
    expect(result[:isError]).to be_falsey
    expect(received).to eq([{ label: '2', max_turns: 2, offset: -3, data: { max_turns: '2' },
                             seats: [{ rank: 1 }], choices: [1, 2] }])
  end

  it 'only coerces a union when the input is unambiguously an integer' do
    invoke(label: 'a', limit: '2', identifier: '42', code: '123')
    invoke(label: 'b', limit: 'auto', offset: nil)
    expect(received).to eq([{ label: 'a', limit: 2, identifier: '42', code: '123' },
                            { label: 'b', limit: 'auto', offset: nil }])
  end

  it 'keeps missing, zero, and already typed arguments distinct' do
    invoke(label: 'a')
    invoke(label: 'b', max_turns: '0')
    invoke(label: 'c', max_turns: 2)
    expect(received).to eq([{ label: 'a' }, { label: 'b', max_turns: 0 }, { label: 'c', max_turns: 2 }])
  end

  it 'lets the SDK reject malformed integers and schema violations before any handler runs' do
    ['', ' ', '2.0', '2x', ' 2', '2 ', '+2', '02', '0x2', '1e0', '1_0', '-1', '11', false, nil].each do |value|
      expect(invoke(label: 'a', max_turns: value)[:isError]).to be(true), value.inspect
    end
    expect(invoke(max_turns: '2')[:isError]).to be(true)
    expect(invoke(label: 'a', extra: '2')[:isError]).to be(true)
    expect(invoke(label: 'a', choices: ['3'])[:isError]).to be(true)
    expect(invoke(label: 'a', active: 'true')[:isError]).to be(true)
    expect(received).to be_empty
  end

  it 'keeps invalid input in the SDK error path and valid input unaffected on the next request' do
    expect(invoke(label: 'a', max_turns: '11')[:content].first[:text]).to include('max_turns')
    expect(invoke(label: 'b', max_turns: '2')[:isError]).to be_falsey
    expect(received).to eq([{ label: 'b', max_turns: 2 }])
  end

  it 'does not mutate the schema or caller-owned arguments during validation' do
    args = { label: 'a', seats: [{ rank: '2' }.freeze].freeze }.freeze
    original = ::MCP::Tool::InputSchema.new(schema).to_h
    tool.input_schema.validate_arguments(args)
    expect(args.dig(:seats, 0, :rank)).to eq('2')
    expect(tool.input_schema.to_h).to eq(original)
  end

  context 'with a prebuilt SDK schema' do
    let(:schema) { ::MCP::Tool::InputSchema.new(properties: { count: { type: 'integer' } }) }

    it 'coerces integer arguments without changing the published schema' do
      invoke(count: '3')
      expect(received).to eq([{ count: 3 }])
      expect(tool.input_schema.to_h).to eq(schema.to_h)
    end
  end

  context 'with a custom validator' do
    let(:schema) do
      Class.new(::MCP::Tool::InputSchema) do
        def validate_arguments(arguments)
          raise ::MCP::Tool::InputSchema::ValidationError, 'custom validation' if arguments[:count].is_a?(String)

          super
        end
      end.new(properties: { count: { type: 'integer' } })
    end

    it 'preserves the declared validation contract' do
      expect(invoke(count: '3')[:isError]).to be(true)
      expect(received).to be_empty
      expect(tool.input_schema).to equal(schema)
    end
  end

  context 'with a metadata-only registry entry' do
    let(:tool) do
      callable = handler.method(:call)
      klass = Class.new { define_singleton_method(:call) { |**args| callable.call(**args) } }
      Legion::MCP::ToolAdapter.from_registry_entry(name: 'counter', input_schema: schema, tool_class: klass)
    end

    it 'normalizes arguments for the metadata dispatch path' do
      invoke(label: '9', max_turns: '2')
      expect(received).to eq([{ label: '9', max_turns: 2 }])
    end
  end

  context 'with a standalone server' do
    let(:tool) { Legion::MCP::Tools::SearchSessions }
    let(:server) { Legion::MCP::Server.build }

    it 'normalizes built-in tools through the same rules' do
      expect(tool).to receive(:search).with('42', limit: 2).and_return([])
      expect(invoke(query: '42', limit: '2')[:isError]).to be_falsey
    end
  end
end
