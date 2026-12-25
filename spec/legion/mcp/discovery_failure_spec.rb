# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::MCP::FunctionDiscovery, 'discovery failure handling' do
  let(:registry) { Legion::Settings::Extensions }
  let(:server) { Legion::MCP::Server }

  before { described_class.reset_discovery! }

  after do
    described_class.reset_discovery!
    %w[reviewer neighbor later].each do |suffix|
      registry.unregister_tool("fixture.#{suffix}")
      server.unregister_tool("fixture_#{suffix}")
    end
  end

  def register(name, &schema)
    tool = Class.new do
      define_singleton_method(:tool_name) { name }
      define_singleton_method(:input_schema, &schema)
      def self.description = 'Synthetic tool'
    end
    registry.register_tool(name, { tool_class: tool, dispatch_type: :class_call, extension: 'fixture', source: :manual })
  end

  def discovered(&action)
    runner = Module.new
    runner.define_singleton_method(:inspect_item, &action)
    described_class.build_tool_class(name: 'fixture_inspection', description: 'Inspect an item',
                                     input_schema: { properties: {} }, runner_module: runner, function_name: :inspect_item)
  end

  it 'preserves a nested schema exception and permits a subsequent discovery after repair' do
    fault = NoMethodError.new('schema callback changed')
    broken = true
    calls = []
    register('fixture.neighbor') { calls << :first; { properties: {} } }
    register('fixture.reviewer') do
      calls << :broken
      raise fault if broken

      { properties: {} }
    end
    register('fixture.later') { calls << :last; { properties: {} } }
    expect { described_class.discover_and_register }.to raise_error { |error| expect(error).to equal(fault) }
    expect(calls).to eq(%i[first broken])
    expect(server.tool_registry.map(&:tool_name)).to include('fixture_neighbor')
    expect(server.tool_registry.map(&:tool_name)).not_to include('fixture_later')

    broken = false
    described_class.discover_and_register
    described_class.discover_and_register
    expect(calls).to eq(%i[first broken broken last])
    expect(server.tool_registry.map(&:tool_name).count('fixture_reviewer')).to eq(1)
  end

  it 'does not turn a catalog schema bug into a missing tool' do
    register('fixture.reviewer') { raise ArgumentError, 'invalid callback' }
    expect { Legion::MCP::CatalogDispatcher.generate_tools_from_catalog }.to raise_error(ArgumentError, 'invalid callback')
  end

  it 'keeps healthy catalog entries on either side of a recoverable schema failure' do
    register('fixture.neighbor') { { properties: {} } }
    register('fixture.reviewer') { raise IOError, 'temporary failure' }
    register('fixture.later') { { properties: {} } }
    expect(Legion::MCP::CatalogDispatcher).to receive(:handle_exception).with(
      an_instance_of(IOError), level: :warn, operation: 'legion.mcp.catalog_dispatcher.generate_tools_from_catalog'
    ).once
    tools = Legion::MCP::CatalogDispatcher.generate_tools_from_catalog.map(&:tool_name)
    expect(tools).to include('fixture_neighbor', 'fixture_later')
    expect(tools).not_to include('fixture_reviewer')
  end

  it 'warns on temporary registration failures and still registers the next tool' do
    register('fixture.reviewer') { raise IOError, 'temporary failure' }
    register('fixture.neighbor') { { properties: {} } }
    expect(described_class).to receive(:handle_exception).with(
      an_instance_of(IOError), level: :warn, operation: 'legion.mcp.function_discovery.register_from_settings_extensions'
    )
    described_class.discover_and_register
    expect(server.tool_registry.map(&:tool_name)).to include('fixture_neighbor')
  end

  it 'raises a programming error from the legacy runner enumeration' do
    allow(registry).to receive(:tools).and_return([])
    hide_const('Legion::Tools::Discovery')
    stub_const('Legion::Extensions', Module.new do
      def self.extensions = [self]
      def self.runner_modules = raise TypeError, 'broken iterator'
    end)
    expect { described_class.discover_and_register }.to raise_error(TypeError, 'broken iterator')
  end

  it 'reports recoverable legacy discovery failures at warning level' do
    allow(registry).to receive(:tools).and_return([])
    hide_const('Legion::Tools::Discovery')
    stub_const('Legion::Extensions', Module.new do
      def self.extensions = [self]
      def self.runner_modules = raise IOError, 'temporary failure'
    end)
    expect(described_class).to receive(:handle_exception).with(
      an_instance_of(IOError), level: :warn, operation: 'legion.mcp.function_discovery.discover_and_register'
    )
    described_class.discover_and_register
  end

  it 'keeps the original programming error from a generated tool' do
    fault = NoMethodError.new('nested callback')
    tool = discovered { |**| raise fault }
    expect { tool.call }.to raise_error { |error| expect(error).to equal(fault) }
  end

  it 'propagates a loaded tool implementation error across the generated adapter' do
    loaded = Class.new do
      def self.tool_name = 'fixture.direct'
      def self.input_schema = { properties: {} }
      def self.description = 'Synthetic callback'
      def self.call(**) = raise TypeError, 'broken handler'
    end
    adapted = Legion::MCP::ToolAdapter.from_legion_tool(loaded)
    expect { adapted.call }.to raise_error(TypeError, 'broken handler')
  end

  it 'preserves a catalog callback error through ingress' do
    allow(Legion::Ingress).to receive(:run).and_raise(ArgumentError, 'unexpected keyword')
    entry = { runner_class: 'Fixture', function: 'inspect_item', tool_name: 'fixture_item', description: 'Synthetic catalog entry' }
    tool = Legion::MCP::CatalogDispatcher.build_tool_class(entry)
    expect { tool.call }.to raise_error(ArgumentError, 'unexpected keyword')
  end

  it 'returns an MCP tool failure and logs the original I/O error once on the discovery owner' do
    fault = IOError.new('source unavailable')
    tool = discovered { |**| raise fault }
    expect(described_class).to receive(:handle_exception).with(
      fault, level: :warn, operation: 'legion.mcp.function_discovery.call'
    ).once.and_call_original
    sdk = ::MCP::Server.new(name: 'fixture', tools: [tool])
    request = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: tool.tool_name, arguments: {} } }
    reply = Legion::JSON.load(sdk.handle_json(Legion::JSON.dump(request)))
    expect(reply).not_to have_key(:error)
    expect(reply.dig(:result, :isError)).to be(true)
    expect(Legion::JSON.load(reply.dig(:result, :content, 0, :text))).to eq(error: 'source unavailable')
  end

  it 'does not re-enter a callable that raises ArgumentError after performing work' do
    calls = []
    target = Class.new do
      define_method(:call) do |legacy = nil, **options|
        calls << [legacy, options]
        raise ArgumentError, 'bad argument inside the callback' unless legacy

        { success: true }
      end
    end
    adapted = Legion::MCP::ToolAdapter.from_registry_entry({ name: 'single_call', tool_class: target })
    expect { adapted.call(value: 1) }.to raise_error(ArgumentError, 'bad argument inside the callback')
    expect(calls).to eq([[nil, { value: 1 }]])
  end

  it 'selects positional hash dispatch for methods requiring an argument with optional keywords' do
    target = Class.new do
      def call(data, **)
        { value: data.fetch(:value) }
      end
    end
    adapted = Legion::MCP::ToolAdapter.from_registry_entry({ name: 'legacy_call', tool_class: target })
    expect(Legion::JSON.load(adapted.call(value: 2).content.first[:text])).to eq(value: 2)
  end

  it 'preserves optional positional hashes and named keywords without speculative invocation' do
    calls = []
    target = Class.new do
      define_method(:call) do |payload = {}, flag: false|
        calls << [payload, flag]
        { success: true }
      end
    end
    adapted = Legion::MCP::ToolAdapter.from_registry_entry({ name: 'mixed_call', tool_class: target })
    expect(Legion::MCP::ToolAdapter).not_to receive(:handle_exception)
    adapted.call(value: 2)
    adapted.call(flag: true)
    adapted.call(value: 3, flag: true)
    adapted.call
    expect(calls).to eq([[{ value: 2 }, false], [{}, true], [{ value: 3, flag: true }, false], [{}, false]])
  end

  [ArgumentError, NoMethodError].each do |type|
    it "preserves a #{type} from the registered session availability callback" do
      fault = type.new('session selection failed')
      calls = 0
      session = server.for_tools(identity: { user_id: 'example' }, names: ['legion.tools']) do
        calls += 1
        raise fault
      end
      tool = session.tools.fetch('legion.tools')
      expect(tool).to be < Legion::MCP::Tools::DiscoverTools
      expect { tool.call }.to raise_error { |error| expect(error).to equal(fault) }
      expect(calls).to eq(1)
    end
  end

  it 'keeps programming errors distinct from operational tool failures through the SDK' do
    [ArgumentError, NoMethodError, RuntimeError].each do |kind|
      count = 0
      tool = Legion::MCP::Tools::DiscoverTools.for_session do
        count += 1
        raise kind, 'fixture availability failure'
      end
      sdk = ::MCP::Server.new(name: 'fixture', tools: [tool], server_context: { identity: { user_id: 'example' } })
      request = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: tool.tool_name, arguments: {} } }
      reply = Legion::JSON.load(sdk.handle_json(Legion::JSON.dump(request)))
      expect(count).to eq(1)
      if kind == RuntimeError
        expect(reply.dig(:result, :isError)).to be(true)
        expect(reply).not_to have_key(:error)
      else
        expect(reply.dig(:error, :code)).to eq(-32_603)
        expect(reply).not_to have_key(:result)
      end
    end
  end
end
