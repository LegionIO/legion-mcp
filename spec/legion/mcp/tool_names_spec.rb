# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp'

RSpec.describe Legion::MCP::ToolNames do
  let(:server) { Legion::MCP::Server }
  let(:prefix) { 'p' * 64 }
  let(:long) { %w[alpha bravo charlie].map { |label| "#{prefix}_#{label}" } }
  let(:literal) { Legion::MCP::ToolAdapter.sanitize_tool_name(long.first) }
  let(:entries) do
    [*long, literal, prefix, 'fixture.read', 'fixture_read'].map.with_index do |name, index|
      schema = { type: 'object', properties: { "p#{index}" => { type: 'string' } }, required: ["p#{index}"] }
      handler = Class.new do
        define_singleton_method(:tool_name) { name }
        define_singleton_method(:description) { name }
        define_singleton_method(:input_schema) { schema }
        def self.call(**) = raise 'Only inspect registrations'
      end
      { name: name, description: name, input_schema: schema, deferred: index != 0,
        tool_class: index.odd? ? nil : handler, dispatch_type: index.odd? ? :mcp_remote : :class_call }
    end
  end

  around do |example|
    original = server.instance_variable_get(:@tool_registry)
    server.instance_variable_set(:@tool_registry, Concurrent::Array.new)
    example.run
  ensure
    server.instance_variable_set(:@tool_registry, original)
    server.reset_caches!
  end

  before do
    allow(Legion::Settings::Extensions).to receive(:tools) { entries }
    allow(Legion::Settings::Extensions).to receive(:find_tool) { |name| entries.find { |row| row[:name] == name } }
    allow(Legion::Settings::Extensions).to receive(:filter_tools).with(deferred: false) { entries.reject { |entry| entry[:deferred] } }
  end

  def list(client:, **)
    request = Legion::JSON.dump({ jsonrpc: '2.0', id: 1, method: 'tools/list', params: {} })
    Legion::JSON.load(client.handle_json(request)).fetch(:result).fetch(:tools)
  end

  def invoke(client:, name:, arguments:, **)
    request = Legion::JSON.dump({ jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: name, arguments: arguments } })
    Legion::JSON.load(client.handle_json(request)).fetch(:result)
  end

  def mapping(tools:, **)
    tools.select { |tool| tool.respond_to?(:legion_tool_entry) }.to_h { |tool| [tool.legion_tool_entry.fetch(:name), tool.tool_name] }
  end

  it 'reserves short names first and binds the same protocol names in every discovery path' do
    expected = described_class.assign(entries: entries)
    expect(expected.values.uniq.size).to eq(entries.size)
    expect(expected.values).to all(match(/\A[a-zA-Z0-9_-]{1,64}\z/))
    [prefix, literal, 'fixture_read'].each { |name| expect(expected.fetch(name)).to eq(name) }
    expect(expected.fetch(long.first)).not_to eq(literal)
    expect(described_class.assign(entries: entries.reverse)).to eq(expected)
    expect(mapping(tools: Legion::MCP::CatalogDispatcher.generate_tools_from_catalog)).to eq(expected)
    Legion::MCP::FunctionDiscovery.register_from_settings_extensions
    expect(mapping(tools: server.tool_registry)).to eq(expected)
    entries.reverse!
    server.rebuild_tool_registry
    adapters = server.tool_registry.select { |tool| tool.respond_to?(:legion_tool_entry) }
    expect(mapping(tools: adapters)).to eq(expected)
    expect(adapters.reject { |tool| Legion::MCP::DeferredRegistry.deferred?(tool) }.map(&:tool_name)).to eq([expected.fetch(long.first)])
    adapters.each do |adapter|
      entry = adapter.legion_tool_entry
      expect(adapter.legion_tool_class).to equal(entry[:tool_class]) if entry[:tool_class]
      expect(adapter.to_h.fetch(:inputSchema).fetch(:required)).to eq(entry[:input_schema][:required])
    end
  end

  it 'publishes one native name through rediscovery and retains explicit aliases and model registrations' do
    native = server::MCP_SPECIFIC_TOOLS
    dotted = native.map(&:tool_name)
    entries.replace([
                      entries[0].merge(name: 'legion_plan', source: :manual),
                      entries[1].merge(name: 'legion:tools'),
                      entries[2].merge(name: 'audit_copy', source: :manual, tool_class: Legion::MCP::Tools::ToolAudit)
                    ])
    allow(Legion::Settings::Extensions).to receive(:register_tool) do |name, metadata|
      entries.reject! { |row| row[:name] == name }
      entries << metadata.merge(name: name)
    end

    names = nil
    3.times do
      client = server.build(warm_embeddings: false)
      assigned = described_class.assign(entries: entries)
      expect(assigned.fetch('legion.tools')).to eq('legion_tools')
      expect(assigned.fetch('legion:tools')).not_to eq('legion_tools')
      expect(mapping(tools: Legion::MCP::CatalogDispatcher.generate_tools_from_catalog)).to eq(assigned)
      names ||= dotted + ['legion_plan', 'audit_copy', assigned.fetch('legion:tools')]
      expect(list(client: client).map { |item| item.fetch(:name) }).to match_array(names)
      expect(client.tools.fetch('legion_plan').legion_tool_class).to equal(entries[0][:tool_class])
      expect(client.tools.fetch('audit_copy').legion_tool_class).to equal(Legion::MCP::Tools::ToolAudit)
      expect(entries.select { |row| row[:source] == :mcp_builtin }.map { |row| row[:name] }).to match_array(dotted)
      Legion::MCP::FunctionDiscovery.register_from_settings_extensions
      expect(server.tool_registry.map(&:tool_name)).to match_array(names)
      server.rebuild_tool_registry
      expect(list(client: client).map { |item| item.fetch(:name) }).to match_array(names)
      expect(server.tool_registry.map(&:tool_name)).to match_array(names)
    end
  end

  it 'keeps a generated alias out of a literal grant and retires a stale binding on refresh' do
    server.rebuild_tool_registry
    identity = { user_id: 'fixture', role: :reader }
    policy = Legion::Settings[:mcp][:roles]
    policy[:reader] = { tools: [literal] }
    client = server.for_tools(identity: identity, names: described_class.assign(entries: entries).values)
    expect(list(client: client).map { |row| row[:description] }).to eq([literal])
    original = client.tools.fetch(literal)
    policy[:reader][:tools] = []
    expect(list(client: client)).to be_empty
    policy[:reader][:tools] = [literal]
    expect(list(client: client).map { |row| row[:description] }).to eq([literal])
    entries.reject! { |entry| entry[:name] == literal }
    server.rebuild_tool_registry
    expect(list(client: client)).to be_empty
    expect(server.send(:permitted_tool?, scope: nil, name: literal, tool: original, context: { identity: identity })).to be(false)
  end

  it 'keeps the same class and remote dispatch target for each advertised name' do
    entries[1][:mcp_server] = 'fixture'
    names = described_class.assign(entries: entries)
    first, remote_name = long.take(2).map { |raw| names.fetch(raw) }
    remote = double('offline client')
    expect(entries[0][:tool_class]).to receive(:call).with(hash_including(p0: 'a')).once.and_return('first')
    expect(Legion::MCP::Client::Pool).to receive(:connection_for).with('fixture').once.and_return(remote)
    expect(remote).to receive(:call_tool).with(name: long[1], arguments: hash_including(p1: 'b'), context: anything).once.and_return('second')
    server.rebuild_tool_registry
    client = server.for_tools(identity: { user_id: 'sample' }, names: [first, remote_name])
    expect(list(client: client).map { |tool| tool[:name] }).to contain_exactly(first, remote_name)
    expect(invoke(client: client, name: first, arguments: { p0: 'a' }).dig(:content, 0, :text)).to eq('first')
    expect(invoke(client: client, name: remote_name, arguments: { p1: 'b' }).dig(:content, 0, :text)).to eq('second')
  end

  it 'keeps a restrictive legacy tier until the exact new tool has an explicit mapping' do
    entries.replace(entries.take(3))
    entries.first[:mcp_tier] = :low
    names = described_class.assign(entries: entries)
    policy = Legion::Settings[:mcp]
    policy[:governance] = { enabled: true, tool_risk_tiers: { prefix => :high } }
    policy[:roles][:reader] = { tools: [names.fetch(long.first)] }
    server.rebuild_tool_registry
    identity = { user_id: 'sample', role: :reader, risk_tier: :medium }
    expect(list(client: server.for_tools(identity: identity, names: names.values))).to be_empty
    approved = server.for_tools(identity: identity.merge(risk_tier: :high), names: names.values)
    expect(list(client: approved).map { |row| row[:description] }).to eq([long.first])
    policy[:governance][:tool_risk_tiers][names.fetch(long.first)] = :medium
    selected = server.for_tools(identity: identity, names: names.values)
    expect(list(client: selected).map { |row| row[:description] }).to eq([long.first])
    policy[:governance][:tool_risk_tiers][names.fetch(long.first)] = :critical
    expect(list(client: selected)).to be_empty
    expect(invoke(client: selected, name: names.fetch(long.first), arguments: { p0: 'held' })[:isError]).to be(true)
  end

  it 'does not inherit a low tier or an exact role grant from the old shared prefix' do
    entries.replace(entries.take(3))
    names = described_class.assign(entries: entries)
    Legion::Settings[:mcp][:governance] = { enabled: true, tool_risk_tiers: { prefix => :low } }
    Legion::Settings[:mcp][:roles][:reader] = { tools: [prefix] }
    server.rebuild_tool_registry
    identity = { user_id: 'sample', role: :reader, risk_tier: :high }
    expect(list(client: server.for_tools(identity: identity, names: names.values))).to be_empty
    expect(list(client: server.for_tools(identity: { user_id: 'sample', risk_tier: :low }, names: names.values))).to be_empty
  end

  it 'retains high-risk limits when settings arrive with symbol keys and string values' do
    entries.replace(entries.take(3))
    names = described_class.assign(entries: entries)
    loaded = Legion::JSON.load(Legion::JSON.dump({ enabled: true, tool_risk_tiers: { prefix => 'high' } }))
    Legion::Settings[:mcp][:governance] = loaded
    server.rebuild_tool_registry
    reader = { user_id: 'sample', risk_tier: :medium }
    expect(list(client: server.for_tools(identity: reader, names: names.values))).to be_empty
    loaded[:tool_risk_tiers][names.fetch(long.first).to_sym] = 'medium'
    approved = server.for_tools(identity: reader, names: names.values)
    expect(list(client: approved).map { |row| row[:description] }).to eq([long.first])
  end

  it 'shows a manual report in a compressed summary only for its active session grant' do
    report = 'legion.mind_growth_status'
    make_report = lambda do
      Class.new(::MCP::Tool) do
        tool_name report
        description 'Manual report'
        input_schema(properties: {})
      end
    end
    server.register_tool(Legion::MCP::Tools::DiscoverTools)
    server.register_tool(make_report.call)
    session = -> { server.for_tools(identity: { user_id: 'fixture' }, names: ['legion.tools', report]) }
    summary = lambda do |client|
      response = invoke(client: client, name: 'legion.tools', arguments: {})
      Legion::JSON.load(response.dig(:content, 0, :text)).find { |row| row[:category] == 'mind_growth' }
    end
    retained = session.call
    expect(retained.server_context.keys).to match_array(%i[identity conversation_id trace_id])
    expect(Ractor.shareable?(retained.server_context)).to be(true)
    expect(summary.call(retained)).to include(tool_count: 1, tools: [report])
    server.unregister_tool(report)
    server.register_tool(make_report.call)
    expect(summary.call(retained)).to include(tool_count: 0, tools: [])
    expect(summary.call(session.call)).to include(tool_count: 1, tools: [report])
  end

  it 'uses the session catalog for categories, intent ranking and schema discovery without changing the shared index' do
    discovery = Legion::MCP::Tools::DiscoverTools
    server.register_tool(discovery)
    reports = 7.times.map do |index|
      name = "fixture.report_#{index}"
      report = Class.new(::MCP::Tool) do
        tool_name name
        description(index.zero? ? 'invoice' : 'invoice payment totals')
        input_schema(properties: {})

        def self.mcp_category = :reports
      end
      server.register_tool(report)
      name
    end
    one = server.for_tools(identity: { user_id: 'one' }, names: [discovery.tool_name, reports.first])
    two = server.for_tools(identity: { user_id: 'two' }, names: [discovery.tool_name, reports.last])
    shared = Legion::MCP::ContextCompiler.tool_index
    [[one, reports.first], [two, reports.last], [one, reports.first]].each do |client, name|
      lookup = lambda do |**arguments|
        result = invoke(client: client, name: discovery.tool_name, arguments: arguments)
        Legion::JSON.load(result.dig(:content, 0, :text))
      end
      expect(client.tools.fetch(discovery.tool_name).to_h).to eq(discovery.to_h)
      expect(lookup.call(category: 'reports').fetch(:tools).map { |row| row[:name] }).to eq([name])
      expect(lookup.call(intent: 'invoice payment totals').fetch(:matched_tools).map { |row| row[:name] }).to eq([name])
      expect(lookup.call(tool_names: reports, schema: true).fetch(:schemas).map { |row| row[:name] }).to eq([name])
    end
    expect(Legion::MCP::ContextCompiler.tool_index).to equal(shared)
  end

  it 'honors a new literal registration without transferring a retained host grant' do
    entries.replace([entries.first.merge(source: :tools_discovery)])
    server.rebuild_tool_registry
    retained = server.for_tools(identity: { user_id: 'sample' }, names: [literal])
    expect(list(client: retained).map { |row| row[:name] }).to eq([literal])
    entries << entries.first.merge(name: literal, source: :manual, tool_class: nil, dispatch_type: :mcp_remote)
    expect(list(client: retained)).to be_empty
    Legion::MCP::FunctionDiscovery.register_from_settings_extensions
    expect(mapping(tools: server.tool_registry)).to eq(described_class.assign(entries: entries))
    expect(list(client: retained)).to be_empty
  end

  it 'withdraws a host tool before refresh and keeps unrelated grants during rediscovery' do
    entries.replace([entries.first.merge(name: 'fixture_report', source: :tools_discovery)])
    allow(server).to receive(:register_mcp_tools_in_settings_extensions)
    client = server.build(warm_embeddings: false)
    manual = Class.new(::MCP::Tool) do
      tool_name 'fixture_manual'
      description 'Manual report'
      input_schema(properties: {})
    end
    server.register_tool(manual)
    identity = { user_id: 'fixture' }
    names = %w[fixture_manual fixture_report]
    scoped = server.for_tools(identity: identity, names: names)
    expect(list(client: scoped).map { |row| row[:name] }).to match_array(names)
    allow(Legion::MCP::ToolNames).to receive(:each_sdk_entry).and_call_original
    Legion::MCP::FunctionDiscovery.register_from_settings_extensions
    expect(Legion::MCP::ToolNames).to have_received(:each_sdk_entry).once
    expect(list(client: scoped).map { |row| row[:name] }).to match_array(names)
    compiler = Legion::MCP::ContextCompiler
    expect(compiler.tool_index).to have_key('fixture_report')
    expect(server.tool_registry).to be_frozen
    original = entries.shift
    expect(compiler.tool_index).not_to have_key('fixture_report')
    expect(list(client: client).map { |row| row[:name] }).not_to include('fixture_report')
    expect(list(client: scoped).map { |row| row[:name] }).to eq(['fixture_manual'])
    expect(invoke(client: client, name: 'fixture_report', arguments: { p0: 'held' })[:isError]).to be(true)
    entries << original.merge(registered_at: Time.now)
    2.times { Legion::MCP::FunctionDiscovery.register_from_settings_extensions }
    expect(list(client: scoped).map { |row| row[:name] }).to eq(['fixture_manual'])
    current = server.for_tools(identity: identity, names: names)
    expect(list(client: current).map { |row| row[:name] }).to match_array(names)
  end

  it 'preserves a retained server while the registration is unchanged and withholds a replacement' do
    allow(server).to receive(:register_mcp_tools_in_settings_extensions)
    label = described_class.assign(entries: entries).fetch(long.first)
    Legion::Settings[:mcp][:roles][:reader] = { tools: [label] }
    client = server.build(identity: { user_id: 'sample', role: :reader }, warm_embeddings: false)
    original = entries.first.fetch(:tool_class)
    expect(original).to receive(:call).once.and_return('confirmed')
    server.rebuild_tool_registry
    expect(list(client: client).map { |row| row[:name] }).to eq([label])
    expect(invoke(client: client, name: label, arguments: { p0: 'ok' }).dig(:content, 0, :text)).to eq('confirmed')
    entries[0] = entries.first.merge(tool_class: entries[2].fetch(:tool_class))
    server.rebuild_tool_registry
    expect(list(client: client)).to be_empty
    expect(invoke(client: client, name: label, arguments: { p0: 'held' })[:isError]).to be(true)
  end
end
