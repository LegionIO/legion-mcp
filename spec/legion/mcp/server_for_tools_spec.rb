# frozen_string_literal: true

require 'spec_helper'
require 'mcp/server_session'

RSpec.describe Legion::MCP::Server, '.for_tools' do
  let(:identity) { { user_id: +'owner', worker_id: +'agent', role: +'reviewer', risk_tier: :low } }
  let(:names) { ['research.read'] }
  let(:calls) { [] }
  let(:reader) { tool(name: 'research.read') }
  let(:editor) { tool(name: 'research.edit') }
  let(:registry) { Concurrent::Array.new([reader, editor]) }
  let(:settings) { Legion::Settings[:mcp] }
  let(:server) { described_class.for_tools(identity: identity, names: names, conversation_id: 'goal-1', trace_id: 'attempt-1') }

  around do |example|
    prior = Legion::MCP::TracingContext.current
    begin
      example.run
    ensure
      Legion::MCP::TracingContext.set(**prior)
    end
  end

  before do
    settings[:roles] = { reviewer: { tools: ['research.*'] } }
    allow(described_class).to receive(:tool_registry).and_return(registry)
    allow(Legion::MCP::Audit).to receive(:emit_tool_call)
    allow(Legion::MCP::Audit).to receive(:emit_governance)
    allow(Legion::MCP::Observer).to receive(:record)
  end

  def tool(name:, **)
    invocations = calls
    Class.new(::MCP::Tool) do
      tool_name name
      description 'Return an observation.'
      input_schema(properties: { query: { type: 'string' } }, required: ['query'], additionalProperties: false)
      define_singleton_method(:call) do |query:, server_context:|
        server_context.require_scopes!('research:read') if query == 'limited'
        invocations << { query: query, identity: server_context[:identity], trace: Legion::MCP::TracingContext.current }
        if query == 'stop'
          server_context.cancellation.cancel(reason: 'stop')
          server_context.raise_if_cancelled!
        end
        raise 'failed probe' if query == 'failure'

        ::MCP::Tool::Response.new([{ type: 'text', text: query }])
      end
    end
  end

  def rpc(method:, params: {}, **options)
    body = Legion::JSON.dump({ jsonrpc: '2.0', id: 3, method: method, params: params })
    reply = server.handle_json(body, **options)
    Legion::JSON.load(reply) if reply
  end

  def listed(**)
    rpc(method: 'tools/list').fetch(:result).fetch(:tools)
  end

  def invoke(name: 'research.read', arguments: { query: 'evidence' }, **options)
    rpc(method: 'tools/call', params: { name: name, arguments: arguments }, **options)
  end

  it 'uses current registered classes without global discovery, configuration or index changes' do
    before = [described_class.current_identity, described_class.conversation_id, described_class.trace_id]
    expect(described_class).not_to receive(:prepare_build)
    expect(described_class).not_to receive(:populate_embedding_index)
    expect(described_class).not_to receive(:reset_caches!)
    expect(::MCP).not_to receive(:configure)

    expect(server).to be_a(::MCP::Server)
    expect([described_class.current_identity, described_class.conversation_id, described_class.trace_id]).to eq(before)
    expect(registry).to eq([reader, editor])
    expect(server.tools.keys).to eq(names)
    expect(listed).to contain_exactly(hash_including(name: reader.tool_name, inputSchema: hash_including(required: ['query'])))
    expect(invoke.dig(:result, :content, 0, :text)).to eq('evidence')
    expect(invoke(name: editor.tool_name).dig(:error, :code)).to eq(-32_602)
    expect(calls.size).to eq(1)
  end

  it 'refuses an empty identity or a malformed list and never expands a wildcard or missing name' do
    [nil, {}, { user_id: '  ' }, { user_id: 'owner', 'role' => 'other' }].each do |unbound|
      expect { described_class.for_tools(identity: unbound, names: names) }.to raise_error(ArgumentError)
    end
    [nil, 'research.read', [:read], ['']].each do |invalid|
      expect { described_class.for_tools(identity: identity, names: invalid) }.to raise_error(ArgumentError)
    end
    names.replace(%w[research.* not_present])
    expect(server.tools).to be_empty
    expect(listed).to eq([])
  end

  it 'captures identity and grants by value, and retains the original trace during a nested call' do
    Legion::MCP::TracingContext.set(conversation_id: 'outer', trace_id: 'parent', request_id: 'incoming',
                                    exchange_id: 'original', tool_call_id: 'initial')
    outer = Legion::MCP::TracingContext.current
    expect(server.server_context[:identity]).to eq(identity)
    identity[:user_id].replace('another')
    identity[:role].replace('another')
    names << editor.tool_name
    expect(listed.map { |entry| entry[:name] }).to eq([reader.tool_name])
    expect(invoke.dig(:result, :isError)).to be(false)
    expect(calls.first[:identity]).to include(user_id: 'owner', role: 'reviewer')
    expect(calls.first[:trace]).to include(conversation_id: 'goal-1', trace_id: 'attempt-1')
    expect(Legion::MCP::Audit).to have_received(:emit_tool_call).with(
      hash_including(caller: hash_including(user_id: 'owner'), status: :success, conversation_id: 'goal-1', trace_id: 'attempt-1')
    )
    expect(Legion::MCP::TracingContext.current).to eq(outer)
    expect(invoke(arguments: { query: 'failure' }).dig(:error, :code)).to eq(-32_603)
    expect(Legion::MCP::TracingContext.current).to eq(outer)
  end

  it 'checks changed role grants, risk tiers and argument validation on an existing session' do
    expect(invoke(arguments: {}).dig(:result, :isError)).to be(true)
    settings[:roles][:reviewer][:tools] = []
    expect(listed).to eq([])
    expect(invoke.dig(:result, :isError)).to be(true)
    settings[:roles][:reviewer][:tools] = names
    settings[:governance] = { enabled: true, tool_risk_tiers: { reader.tool_name => :high } }
    expect(listed).to eq([])
    expect(invoke.dig(:result, :isError)).to be(true)
    expect(calls).to be_empty
    settings[:governance][:tool_risk_tiers][reader.tool_name] = :low
    expect(listed.map { |entry| entry[:name] }).to eq(names)
    expect(invoke.dig(:result, :isError)).to be(false)
    expect(calls.size).to eq(1)
  end

  it 'will not grant a new or replacement registration until a new scope is issued' do
    names << 'research.later'
    expect(listed.size).to eq(1)
    registry.delete(reader)
    expect(listed).to eq([])
    expect(invoke.dig(:result, :isError)).to be(true)
    registry << tool(name: reader.tool_name)
    registry << tool(name: 'research.later')
    expect(listed).to eq([])
    expect(invoke.dig(:result, :isError)).to be(true)
    expect(invoke(name: 'research.later').dig(:error, :code)).to eq(-32_602)
    expect(calls).to be_empty
    expect(described_class.for_tools(identity: identity, names: names).tools.keys).to match_array(names)
  end

  context 'with a live job' do
    let(:job) { { active: true } }
    let(:server) { described_class.for_tools(identity: identity, names: names) { job[:active] } }

    it 'stops advertising and invoking tools as soon as a job expires' do
      expect(listed.size).to eq(1)
      job[:active] = false
      expect(listed).to be_empty
      expect(invoke.dig(:result, :isError)).to be(true)
      expect(calls).to be_empty
    end

    it 'withholds results if the owner changes during a call' do
      allow(reader).to receive(:call).and_wrap_original do |method, **fields|
        job[:active] = false
        method.call(**fields)
      end

      reply = invoke(arguments: { query: 'late evidence' })
      expect(calls.size).to eq(1)
      expect(reply.dig(:result, :isError)).to be(true)
      expect(reply.to_s).not_to include('late evidence')
    end
  end

  it 'does not grant tools that were denied at creation after a later policy expansion' do
    names << editor.tool_name
    settings[:roles][:reviewer][:tools] = [reader.tool_name]
    expect(server.tools.keys).to eq([reader.tool_name])
    settings[:roles][:reviewer][:tools] = ['*']
    expect(listed.map { |row| row[:name] }).to eq([reader.tool_name])
    expect(invoke(name: editor.tool_name).dig(:error, :code)).to eq(-32_602)
    expect(calls).to be_empty
  end

  it 'keeps SDK session, permission and cancellation behavior on the scoped server' do
    session = ::MCP::ServerSession.new(server: server, transport: nil)
    rpc(method: 'initialize', session: session,
        params: { protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: 'scoped-spec', version: '1' } })
    denied = invoke(arguments: { query: 'limited' }, session: session)
    expect(denied.dig(:error, :code)).to eq(-32_600)
    expect(calls).to be_empty

    token = ::MCP::Server::OAuth::AccessToken.new(token: 'spec-token', scopes: ['research:read'])
    allowed = invoke(arguments: { query: 'limited' }, session: session, auth_info: token)
    expect(allowed.dig(:result, :isError)).to be(false)
    expect(invoke(arguments: { query: 'stop' }, session: session, auth_info: token)).to be_nil
    expect(session.in_flight?(3)).to be(false)
    expect(Legion::MCP::TracingContext.current.values).to all(be_nil)
  end
end
