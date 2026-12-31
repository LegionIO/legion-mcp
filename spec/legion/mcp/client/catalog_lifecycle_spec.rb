# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe 'Remote MCP catalog ownership' do
  let(:client) { Legion::MCP::Client }
  let(:pool) { Legion::MCP::Client::Pool }
  let(:registry) { Legion::MCP::Client::ServerRegistry }
  let(:catalog) { Legion::Settings::Extensions }
  let(:transport) { instance_double(::MCP::Client::HTTP, close: nil) }
  let(:sdk) { instance_double(::MCP::Client, connect: nil) }
  let(:listing) { [::MCP::Client::Tool.new(name: 'remote.read', description: 'Read', input_schema: { 'type' => 'object' })] }

  around do |example|
    prior = catalog.instance_variable_get(:@tool_store)
    catalog.instance_variable_set(:@tool_store, Legion::Settings::Extensions::Store.new)
    example.run
  ensure
    catalog.instance_variable_set(:@tool_store, prior)
  end

  after { client.shutdown }

  before do
    client.shutdown
    allow(::MCP::Client::HTTP).to receive(:new).and_return(transport)
    allow(::MCP::Client).to receive(:new).and_return(sdk)
    allow(sdk).to receive(:tools) { listing.dup }
    allow(sdk).to receive(:call_tool).and_return('content' => [{ 'type' => 'text', 'text' => 'ok' }])
  end

  def register(name: 'sample', url: 'https://example.test/mcp')
    client.register(name, transport: :http, url: url)
    pool.connection_for(name)
  end

  def join(worker)
    Timeout.timeout(5) { worker.value }
  end

  it 'normalizes symbol/string IDs through real Settings and dispatch without losing the public result shape' do
    register(name: :sample)
    expect(pool.connection_for('sample')).to equal(pool.connection_for(:sample))
    expect(registry.servers.keys).to eq(['sample'])
    pool.all_tools
    entry = catalog.find_tool('remote.read')
    expect(entry).not_to have_key(:mcp_server)
    expect(entry).to include(source: :mcp_remote, extension: 'mcp:sample')
    response = Legion::MCP::ToolAdapter.from_registry_entry(entry).call
    expect(response.error?).to be(false)
    expect(response.content).to eq([{ 'type' => 'text', 'text' => 'ok' }])
    registry.mark_unhealthy(:sample)
    expect(registry.healthy_servers).to be_empty
    registry.mark_healthy('sample')
    expect(registry.healthy_servers.keys).to eq(['sample'])
    client.deregister(:sample)
    expect(pool.connection_for('sample')).to be_nil
    expect(catalog.find_tool('remote.read')).to be_nil
  end

  it 'keeps unchanged registration identity and reconciles successful empty catalogs while preserving failed refreshes' do
    register
    pool.all_tools
    first = catalog.find_tool('remote.read')
    pool.all_tools
    pool.refresh_tools!
    expect(catalog.find_tool('remote.read')).to eq(first)
    allow(sdk).to receive(:tools).and_raise(IOError, 'offline')
    expect(pool.refresh_tools!).to eq([])
    expect(catalog.find_tool('remote.read')).to eq(first)
    allow(sdk).to receive(:tools) { listing.dup }
    listing.clear
    pool.refresh_tools!
    expect(catalog.find_tool('remote.read')).to be_nil
    listing << ::MCP::Client::Tool.new(name: 'remote.read', description: 'Read', input_schema: { 'type' => 'object' })
    pool.refresh_tools!
    expect(catalog.find_tool('remote.read')).not_to eq(first)
  end

  it 'withdraws only the named owner and preserves a replacement from another owner plus host/manual entries' do
    register(name: 'first')
    pool.all_tools
    register(name: 'second')
    pool.all_tools
    catalog.register_tool('host.read', source: :tools_discovery, extension: 'lex-example')
    catalog.register_tool('manual.read', source: :manual, extension: 'manual')
    client.deregister('first')
    expect(catalog.find_tool('remote.read')).to include(extension: 'mcp:second')
    expect(pool.connection_for('second')).not_to be_nil
    client.shutdown
    expect(catalog.find_tool('remote.read')).to be_nil
    expect(catalog.find_tool('host.read')).not_to be_nil
    expect(catalog.find_tool('manual.read')).not_to be_nil
  end

  it 'keeps retained SDK sessions on unchanged remote rows and immediately withdraws removed rows' do
    previous = Legion::MCP::Server.instance_variable_get(:@tool_registry)
    register
    pool.all_tools
    Legion::MCP::Server.rebuild_tool_registry
    session = Legion::MCP::Server.for_tools(identity: { user_id: 'owner' }, names: ['remote_read'])
    pool.all_tools
    Legion::MCP::Server.rebuild_tool_registry
    request = { jsonrpc: '2.0', id: 1, method: 'tools/list' }
    reply = Legion::JSON.load(session.handle_json(Legion::JSON.dump(request)))
    expect(reply.dig(:result, :tools).map { |row| row[:name] }).to eq(['remote_read'])
    listing.clear
    pool.refresh_tools!
    reply = Legion::JSON.load(session.handle_json(Legion::JSON.dump(request)))
    expect(reply.dig(:result, :tools)).to eq([])
    request.merge!(method: 'tools/call', params: { name: 'remote_read', arguments: {} })
    expect(Legion::JSON.load(session.handle_json(Legion::JSON.dump(request))).dig(:result, :isError)).to be(true)
    expect(sdk).not_to have_received(:call_tool)
  ensure
    Legion::MCP::Server.instance_variable_set(:@tool_registry, previous)
  end

  it 'preserves remote structured failures and metadata for the adapter, audit and LLM-compatible public hash' do
    connection = register
    payload = { 'content' => [{ 'type' => 'text', 'text' => 'partial' }], 'structuredContent' => { 'success' => false }, '_meta' => { 'trace' => 'fixture' } }
    allow(sdk).to receive(:call_tool).and_return('result' => payload)
    allow(Legion::MCP::Audit).to receive(:emit_client_call)
    raw = connection.call_tool(name: 'remote.read')
    expect(raw).to include(content: payload['content'], error: true, structuredContent: payload['structuredContent'], _meta: payload['_meta'])
    expect(Legion::MCP::ToolResult.response(result: raw).to_h).to include(
      content: payload['content'], isError: true, structuredContent: payload['structuredContent'], _meta: payload['_meta']
    )
    expect(Legion::MCP::Audit).to have_received(:emit_client_call).with(hash_including(status: :error))
    allow(sdk).to receive(:call_tool).and_return('content' => [{ 'type' => 'text', 'text' => 'ok' }])
    expect(connection.call_tool(name: 'remote.read')).to eq(content: [{ 'type' => 'text', 'text' => 'ok' }], error: false)
  end

  it 'uses a configured nondefault TTL against controlled monotonic time' do
    connection = register
    clock = { now: 100.0 }
    allow(Concurrent).to receive(:monotonic_time) { clock[:now] }
    Legion::Settings[:mcp][:tool_cache_ttl] = 17
    first = connection.tools
    clock[:now] = 116.0
    expect(connection.tools).to equal(first)
    expect(sdk).to have_received(:tools).once
    clock[:now] = 117.0
    expect(connection.tools).not_to equal(first)
    expect(sdk).to have_received(:tools).twice
  end

  it 'rejects unexpected keywords on the original zero-argument lifecycle APIs' do
    connection = register
    [[:connected?, connection], [:connect, connection], [:disconnect, connection],
     [:all_tools, pool], [:refresh_tools!, pool], [:reset!, pool], [:shutdown, client]].each do |method, receiver|
      expect { receiver.public_send(method, unexpected: true) }.to raise_error(ArgumentError)
    end
  end
  it 'rejects an older cached catalog paused before a newer empty catalog is published' do
    old = nil
    release = nil
    register
    pool.all_tools
    entered = Queue.new
    release = Queue.new
    allow(pool).to receive(:publish_catalog).and_wrap_original do |method, **fields|
      if Thread.current[:old_catalog]
        entered << true
        release.pop
      end
      method.call(**fields)
    end
    old = Thread.new { Thread.current[:old_catalog] = true; pool.all_tools }
    expect(entered.pop(timeout: 5)).to be(true)
    listing.clear
    expect(pool.refresh_tools!).to eq([])
    release << true
    expect(join(old)).to eq([])
    expect(catalog.find_tool('remote.read')).to be_nil
  ensure
    release << true if release && old&.alive?
    old&.join(5)
  end

  it 'serializes reset with publication and withdraws ownership before slow disconnect' do
    publication = nil
    reset = nil
    release = nil
    register
    entered = Queue.new
    release = Queue.new
    reset_started = Queue.new
    reset_done = Queue.new
    allow(catalog).to receive(:register_tool).and_wrap_original do |method, *args|
      if args.first == 'remote.read'
        entered << true
        release.pop
      end
      method.call(*args)
    end
    publication = Thread.new { pool.all_tools }
    expect(entered.pop(timeout: 5)).to be(true)
    reset = Thread.new { reset_started << true; pool.reset!; reset_done << true }
    expect(reset_started.pop(timeout: 5)).to be(true)
    expect(reset_done.pop(timeout: 0.05)).to be_nil
    release << true
    join(publication)
    join(reset)
    expect(catalog.find_tool('remote.read')).to be_nil
  ensure
    release << true if release && publication&.alive?
    publication&.join(5)
    reset&.join(5)
  end

  it 'publishes replacement configuration before waiting on the retired transport' do
    worker = nil
    release = nil
    register
    pool.all_tools
    entered = Queue.new
    release = Queue.new
    allow(transport).to receive(:close) do
      if Thread.current[:replacement]
        entered << true
        release.pop
      end
    end
    worker = Thread.new do
      Thread.current[:replacement] = true
      client.register(:sample, transport: :http, url: 'https://replacement.test/mcp')
    end
    expect(entered.pop(timeout: 5)).to be(true)
    connection = pool.connection_for('sample')
    expect(connection.config[:url]).to eq('https://replacement.test/mcp')
    release << true
    join(worker)
  ensure
    release << true if release && worker&.alive?
    worker&.join(5)
  end

  it 'does not mark a named replacement unhealthy after an old connection fails late' do
    worker = nil
    release = nil
    old = register
    entered = Queue.new
    release = Queue.new
    allow(old).to receive(:tools) do |**|
      entered << true
      release.pop
      raise IOError, 'retired request'
    end
    worker = Thread.new { pool.all_tools }
    expect(entered.pop(timeout: 5)).to be(true)
    client.deregister('sample')
    replacement = register(url: 'https://replacement.test/mcp')
    expect(replacement).not_to equal(old)
    release << true
    expect(join(worker)).to eq([])
    expect(registry.healthy_servers).to have_key('sample')
    expect(pool.all_tools).not_to be_empty
  ensure
    release << true if release && worker&.alive?
    worker&.join(5)
  end
end
