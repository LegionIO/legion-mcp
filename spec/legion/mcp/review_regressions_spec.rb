# frozen_string_literal: true

require 'spec_helper'
require 'digest'

RSpec.describe 'MCP review boundary regressions' do
  let(:server) { Legion::MCP::Server }
  let(:catalog) { Legion::Settings::Extensions }

  around do |example|
    prior_registry = server.instance_variable_get(:@tool_registry)
    prior_store = catalog.instance_variable_get(:@tool_store)
    prior_embedding = Legion::MCP::EmbeddingIndex.instance_variable_get(:@snapshot).get
    config = ::MCP.configuration
    prior_wrapper = config.around_request
    prior_callback = config.instrumentation_callback
    begin
      catalog.instance_variable_set(:@tool_store, Legion::Settings::Extensions::Store.new)
      server.instance_variable_set(:@tool_registry, Concurrent::Array.new(server::MCP_SPECIFIC_TOOLS))
      Legion::MCP::FunctionDiscovery.reset_discovery!
      Legion::MCP::Patterns::Store.reset!
      example.run
    ensure
      server.instance_variable_set(:@tool_registry, prior_registry)
      catalog.instance_variable_set(:@tool_store, prior_store)
      Legion::MCP::EmbeddingIndex.instance_variable_get(:@snapshot).set(prior_embedding)
      Legion::MCP::FunctionDiscovery.reset_discovery!
      Legion::MCP::Patterns::Store.reset!
      config.around_request = prior_wrapper
      config.instrumentation_callback = prior_callback
    end
  end

  def handler(name:, &action)
    Class.new do
      define_singleton_method(:tool_name) { name }
      def self.description = 'Review fixture'
      def self.input_schema = { properties: {} }
      define_singleton_method(:call, &action)
    end
  end

  def register(name:, tool:, source: :tools_discovery)
    catalog.register_tool(name, tool_class: tool, source: source, extension: 'fixture', dispatch_type: :class_call)
  end

  def rpc(sdk:, method:, params: {})
    Legion::JSON.load(sdk.handle_json(Legion::JSON.dump({ jsonrpc: '2.0', id: 1, method: method, params: params })))
  end

  it 'builds each schema once, preserves the published snapshot while building and recovers neighboring entries' do
    original = server.tool_registry.map(&:tool_name)
    reads = []
    snapshots = []
    published = server
    %w[first broken last].each do |name|
      tool = handler(name: "review.#{name}") { |**| { success: true } }
      tool.define_singleton_method(:input_schema) do
        reads << name
        snapshots << published.tool_registry.map(&:tool_name)
        raise IOError, 'temporarily unavailable' if name == 'broken'

        { properties: {} }
      end
      register(name: tool.tool_name, tool: tool)
    end
    expect(Legion::MCP::CatalogDispatcher).to receive(:handle_exception).with(
      an_instance_of(IOError), level: :warn, operation: 'legion.mcp.catalog_dispatcher.generate_tools_from_catalog'
    ).once
    sdk = server.build(warm_embeddings: false)
    expect(reads).to eq(%w[first broken last])
    expect(snapshots).to all(eq(original))
    expect(rpc(sdk: sdk, method: 'tools/list').dig(:result, :tools).map { |row| row[:name] }).to include('review_first', 'review_last')
    expect(sdk.tools).not_to have_key('review_broken')
  end

  it 'keeps the previous registry when a schema programming error aborts a complete build' do
    original = server.tool_registry
    tool = handler(name: 'review.broken') { |**| nil }
    tool.define_singleton_method(:input_schema) { raise ArgumentError, 'schema bug' }
    register(name: tool.tool_name, tool: tool)
    expect { server.build(warm_embeddings: false) }.to raise_error(ArgumentError, 'schema bug')
    expect(server.tool_registry).to eq(original)
  end

  it 'keeps an unchanged scoped registration through rebuild and requires a fresh grant for a replacement' do
    calls = []
    tool = handler(name: 'review.read') { |**| calls << :read; { success: true } }
    register(name: tool.tool_name, tool: tool)
    server.rebuild_tool_registry
    sdk = server.for_tools(identity: { user_id: 'owner' }, names: ['review_read'])
    granted = sdk.tools.fetch('review_read')
    server.rebuild_tool_registry
    expect(server.tool_registry).not_to include(granted)
    expect(rpc(sdk: sdk, method: 'tools/list').dig(:result, :tools).map { |row| row[:name] }).to eq(['review_read'])
    expect(rpc(sdk: sdk, method: 'tools/call', params: { name: 'review_read', arguments: {} }).dig(:result, :isError)).to be(false)
    replacement = handler(name: 'review.read') { |**| calls << :replacement; { success: true } }
    register(name: replacement.tool_name, tool: replacement)
    server.rebuild_tool_registry
    expect(rpc(sdk: sdk, method: 'tools/list').dig(:result, :tools)).to eq([])
    expect(rpc(sdk: sdk, method: 'tools/call', params: { name: 'review_read', arguments: {} }).dig(:result, :isError)).to be(true)
    expect(calls).to eq([:read])
  end

  it 'consumes hosted registrations without running host discovery or raw extension enumeration' do
    discovery = Module.new
    stub_const('Legion::Tools::Discovery', discovery)
    expect(discovery).not_to receive(:discover_and_register)
    register(name: 'review.hosted', tool: handler(name: 'review.hosted') { |**| { success: false } })
    2.times do
      sdk = server.build(warm_embeddings: false)
      expect(rpc(sdk: sdk, method: 'tools/call', params: { name: 'review_hosted', arguments: {} }).dig(:result, :isError)).to be(true)
    end
  end

  it 'retains legacy standalone generated names across builds that publish builtin Settings rows' do
    hide_const('Legion::Tools::Discovery')
    runner = Module.new do
      def self.settings = { functions: { inspect_item: { expose: true } } }
      def self.inspect_item(**) = { success: true }
    end
    extension = Module.new
    extension.define_singleton_method(:runner_modules) { [runner] }
    extensions = Module.new
    extensions.define_singleton_method(:extensions) { [extension] }
    stub_const('Legion::Extensions', extensions)
    2.times do
      sdk = server.build(warm_embeddings: false)
      expect(sdk.tools).to have_key('legion.generated.inspect_item')
      expect(rpc(sdk: sdk, method: 'tools/call', params: { name: 'legion.generated.inspect_item', arguments: {} }).dig(:result, :isError)).to be(false)
    end
  end

  it 'invalidates the embedding snapshot once per registry update' do
    expect(Legion::MCP::EmbeddingIndex).to receive(:reset!).once.and_call_original
    server.rebuild_tool_registry
  end

  it 'lists, categorizes and fully loads the advertised plan name' do
    sdk = server.build(warm_embeddings: false)
    plan = rpc(sdk: sdk, method: 'tools/list').dig(:result, :tools).find { |row| row[:name] == 'legion.plan' }
    expect(plan).to include(inputSchema: hash_including(required: ['goal']))
    meta = Legion::MCP::ContextCompiler.compressed_catalog.find { |row| row[:category] == :meta }
    expect(meta[:tools]).to include('legion.plan')
    expect(Legion::MCP::DeferredRegistry.deferred?(Legion::MCP::Tools::PlanAction)).to be(false)
  end

  it 'preserves the same native response at loaded, standalone, catalog and task boundaries' do
    native = ::MCP::Tool::Response.new([{ type: 'text', text: 'partial' }], error: true,
                                      structured_content: { success: false }, meta: { trace: 'fixture' })
    loaded = handler(name: 'review.native') { |**| native }
    runner = Module.new
    runner.define_singleton_method(:inspect_item) { |**| native }
    discovered = Legion::MCP::FunctionDiscovery.build_tool_class(
      name: 'review.generated', description: 'Fixture', input_schema: { properties: {} }, runner_module: runner, function_name: :inspect_item
    )
    catalog_tool = Legion::MCP::CatalogDispatcher.build_tool_class(
      runner_class: 'Fixture', function: 'inspect_item', tool_name: 'review.catalog', description: 'Fixture'
    )
    allow(Legion::Ingress).to receive(:run).and_return(native)
    [Legion::MCP::ToolAdapter.from_legion_tool(loaded).call, discovered.call, catalog_tool.call,
     Legion::MCP::Tools::RunTask.call(task: 'fixture.items.inspect_item')].each { |response| expect(response).to equal(native) }
  end

  it 'preserves structured hash fields, explicit empty content and opaque text with both key conventions' do
    [false, true].each do |string_keys|
      receipt = { content: [{ type: 'text', text: 'partial' }], structuredContent: { success: false }, _meta: { trace: 'fixture' } }
      receipt = receipt.transform_keys(&:to_s) if string_keys
      wire = Legion::MCP::ToolResult.response(result: receipt).to_h
      expect(wire).to include(content: receipt.fetch(string_keys ? 'content' : :content), isError: true,
                             structuredContent: { success: false }, _meta: { trace: 'fixture' })
    end
    expect(Legion::MCP::ToolResult.response(result: '{"success":false}').error?).to be(false)
    expect(Legion::MCP::ToolResult.response(result: { content: [] }).to_h).not_to have_key(:structuredContent)
    expect(Legion::MCP::ToolResult.response(result: { structuredContent: [1, 2] }).content_provided?).to be(false)
    expect(Legion::MCP::ToolResult.response(result: { content: [], structuredContent: [1, 2] }).content_provided?).to be(true)
  end
  it 'records chain failures as misses, preserves ordered native results and never replays work' do
    calls = []
    good = ::MCP::Tool::Response.new([{ type: 'text', text: 'completed' }])
    bad = ::MCP::Tool::Response.new([{ type: 'text', text: 'partial' }], error: true,
                                   structured_content: { success: false }, meta: { trace: 'fixture' })
    tools = [handler(name: 'review.first') { |**| calls << :first; good },
             handler(name: 'review.failed') { |**| calls << :failed; bad },
             handler(name: 'review.never') { |**| calls << :never; { success: true } }]
    server.instance_variable_set(:@tool_registry, Concurrent::Array.new(tools))
    [tools[1, 1], tools].each_with_index do |chain, index|
      intent = "chain #{index}"
      hash = Digest::SHA256.hexdigest(intent)
      Legion::MCP::Patterns::Store.store(intent_hash: hash, intent_text: intent, tool_chain: chain.map(&:tool_name),
                                        confidence: 0.9, hit_count: 0, miss_count: 0, created_at: Time.now, last_hit_at: Time.now - 30)
      expect(Legion::MCP::Patterns::Store).not_to receive(:learn_response_template)
      result = Legion::MCP::Tools::DoAction.call(intent: intent)
      expect(result.error?).to be(true)
      if index.zero?
        expect(result).to equal(bad)
      else
        partial = Legion::JSON.load(result.content.first[:text])
        expect(partial.map { |row| row.dig(:content, 0, :text) }).to eq(%w[completed partial])
        expect(partial.last).to include(structuredContent: { success: false }, _meta: { trace: 'fixture' }, isError: true)
      end
      pattern = Legion::MCP::Patterns::Store.lookup(hash)
      expect(pattern).to include(hit_count: 0, miss_count: 1)
      expect(pattern[:confidence]).to be_within(0.0001).of(0.85)
    end
    expect(calls).to eq(%i[failed first failed])
  end
  it 'retains original hash response metadata with Tier0 annotations' do
    tool = handler(name: 'review.metadata') do |**|
      { 'content' => [{ type: 'text', text: 'partial' }], 'structuredContent' => { success: false }, '_meta' => { trace: 'fixture' } }
    end
    server.instance_variable_set(:@tool_registry, Concurrent::Array.new([tool]))
    Legion::MCP::Patterns::Store.store(intent_hash: Digest::SHA256.hexdigest('metadata'), intent_text: 'metadata', tool_chain: [tool.tool_name],
                                      confidence: 0.9, hit_count: 0, miss_count: 0, created_at: Time.now, last_hit_at: Time.now - 30)
    expect(Legion::MCP::Tools::DoAction.call(intent: 'metadata').to_h).to include(
      isError: true, structuredContent: { success: false }, _meta: hash_including(trace: 'fixture', tier: 0)
    )
  end

  it 'stores document embeddings for promoted intents and queries semantic patterns explicitly' do
    served = []
    embedder = lambda do |text, task:|
      served << [task, text]
      task == :document ? [1.0, 0.0] : [0.9, 0.1]
    end
    Legion::MCP::EmbeddingIndex.build_from_tool_data([{ name: 'review', description: 'status', params: [] }], embedder: embedder)
    [' Check STATUS ', 'check  status', "CHECK\tSTATUS"].each do |intent|
      Legion::MCP::Observer.record_intent_with_result(intent: intent, tool_name: 'review', success: true)
    end
    pattern = Legion::MCP::Patterns::Store.lookup(Digest::SHA256.hexdigest('check status'))
    expect(pattern[:intent_vector]).to eq([1.0, 0.0])
    Legion::MCP::TierRouter.route(intent: 'different status')
    expect(served.last(2)).to eq([[:document, 'check status'], [:query, 'different status']])
    expect(Legion::MCP::GapDetector.normalize_intent(" CHECK\tSTATUS ")).to eq('check status')
    expect(Legion::MCP::TierRouter.normalize_intent('  CHECK  STATUS ')).to eq('check status')
  end

  it 'validates injected consumer vectors, preserves programming errors and logs operational failures once' do
    index = Legion::MCP::EmbeddingIndex
    allow(index).to receive(:embedder).and_return(->(_text) { [Float::NAN] })
    expect(Legion::MCP::Observer.try_embed('status')).to be_nil
    expect(Legion::MCP::TierRouter.try_semantic_lookup('status')).to be_nil
    allow(index).to receive(:embedder).and_return(->(_text) { raise ArgumentError, 'callback bug' })
    expect { Legion::MCP::Observer.try_embed('status') }.to raise_error(ArgumentError, 'callback bug')
    expect { Legion::MCP::TierRouter.try_semantic_lookup('status') }.to raise_error(ArgumentError, 'callback bug')
    allow(index).to receive(:embedder).and_return(->(_text) { raise IOError, 'backend unavailable' })
    expect(index).to receive(:handle_exception).with(an_instance_of(IOError), level: :warn, operation: :mcp_embed).twice
    expect(Legion::MCP::Observer.try_embed('status')).to be_nil
    expect(Legion::MCP::TierRouter.try_semantic_lookup('status')).to be_nil
  end

  it 'shares finite similarity behavior for invalid vectors and large finite components' do
    pairs = [[nil, [1]], [[], []], [[0, 0], [1, 1]], [[1, 2], [1]], [[1, Float::INFINITY], [1, 2]], [['bad'], [1]]]
    pairs.each do |left, right|
      expect(Legion::MCP::EmbeddingIndex.cosine_similarity(left, right)).to eq(0.0)
      expect(Legion::MCP::Patterns::Store.cosine_similarity(left, right)).to eq(0.0)
    end
    large = [1e300, -1e300]
    expect(Legion::MCP::EmbeddingIndex.cosine_similarity(large, large)).to be_within(1e-10).of(1.0)
    expect(Legion::MCP::Patterns::Store.cosine_similarity([1, 0], [0, 1])).to eq(0.0)
  end
  it 'honors standalone MCP opt-outs with explicit runner precedence and separate remote invocation policy' do
    hide_const('Legion::Tools::Discovery')
    runner = Module.new do
      def self.settings = { functions: { read: { expose: true }, hidden: { expose: true } } }
      def self.definition_for(name) = name == :hidden ? { mcp_exposed: false } : nil
      def self.read(**) = { success: true }
      def self.hidden(**) = { success: true }
      def self.remote_invocable? = false
    end
    extension = Module.new do
      def self.mcp_tools? = false
    end
    extension.define_singleton_method(:runner_modules) { [runner] }
    extensions = Module.new
    extensions.define_singleton_method(:extensions) { [extension] }
    stub_const('Legion::Extensions', extensions)
    expect(server.build(warm_embeddings: false).tools.keys).not_to include('legion.generated.read')
    runner.define_singleton_method(:mcp_tools?) { true }
    expect(server.build(warm_embeddings: false).tools.keys).to include('legion.generated.read')
    expect(server.tool_registry.map(&:tool_name)).not_to include('legion.generated.hidden')
    runner.define_singleton_method(:mcp_tools?) { false }
    expect(Legion::MCP::FunctionDiscovery.tools_from_runner(runner_module: runner)).to eq([])
    expect(server.build(warm_embeddings: false).tools.keys).not_to include('legion.generated.read')
  end
  it 'returns operational chain failure after completed work without retrying either tool' do
    calls = []
    tools = [handler(name: 'review.completed') { |**| calls << :completed; { output: 'saved' } },
             handler(name: 'review.offline') { |**| calls << :offline; raise IOError, 'offline' }]
    server.instance_variable_set(:@tool_registry, Concurrent::Array.new(tools))
    Legion::MCP::Patterns::Store.store(intent_hash: Digest::SHA256.hexdigest('recover'), intent_text: 'recover', tool_chain: tools.map(&:tool_name),
                                      confidence: 0.9, hit_count: 0, miss_count: 0, created_at: Time.now, last_hit_at: Time.now - 30)
    expect(Legion::MCP::TierRouter).to receive(:handle_exception).with(
      an_instance_of(IOError), level: :warn, operation: 'legion.mcp.tier_router.execute_tool_chain'
    ).once
    result = Legion::MCP::Tools::DoAction.call(intent: 'recover')
    expect(result.error?).to be(true)
    expect(Legion::JSON.load(result.content.first[:text])).to eq([{ output: 'saved' }, { error: 'offline' }])
    expect(calls).to eq(%i[completed offline])
  end
end
