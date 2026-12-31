# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp/tool_result'

RSpec.describe Legion::MCP::ToolResult do
  it 'terminates on cyclic task envelopes and still finds an explicit failure' do
    cyclic = {}
    cyclic[:result] = cyclic
    expect(described_class.failed?(result: cyclic)).to be(false)
    cyclic[:structuredContent] = { 'results' => { 'success' => false } }
    expect(described_class.failed?(result: cyclic)).to be(true)
  end

  it 'leaves native response content and its explicit error bit intact' do
    content = [{ type: 'image', data: 'c2FtcGxl', mimeType: 'image/png' }]
    response = ::MCP::Tool::Response.new(content, error: true)
    expect(described_class.failed?(result: response)).to be(true)
    expect(response.content).to eq(content)
  end

  describe 'runner entry points' do
    let(:receipt) { { success: true, results: { status: 'task.failed', output: 'partial' } }.freeze }
    let(:runner) do
      saved = receipt
      Class.new do
        define_singleton_method(:execute) { |**| saved }
        define_singleton_method(:call) { |**| saved }
      end
    end

    it 'preserves explicit failures returned through catalog dispatch' do
      tool = Legion::MCP::CatalogDispatcher.build_tool_class(
        runner_class: 'ExampleRunner', function: 'execute', tool_name: 'example.execute',
        description: 'Execute a task', input_schema: { properties: {} }
      )
      allow(Legion::Ingress).to receive(:run).and_return(receipt)
      response = tool.call
      expect(response.error?).to be(true)
      expect(Legion::JSON.load(response.content.first[:text])).to eq(receipt)
    end

    it 'preserves explicit failures returned by a discovered function' do
      tool = Class.new(::MCP::Tool)
      Legion::MCP::FunctionDiscovery.wire_call_method(tool, runner, :execute)
      response = tool.call
      expect(response.error?).to be(true)
      expect(Legion::JSON.load(response.content.first[:text])).to eq(receipt)
    end

    it 'preserves explicit failures returned by metadata-only adapters' do
      tool = Legion::MCP::ToolAdapter.from_registry_entry(
        name: 'example.execute', tool_class: runner, input_schema: { properties: {} }
      )
      response = tool.call
      expect(response.error?).to be(true)
      expect(Legion::JSON.load(response.content.first[:text])).to eq(receipt)
    end

    it 'records failed intent feedback for a matched tool without removing its partial output' do
      allow(Legion::MCP::TierRouter).to receive(:route).and_return(nil)
      allow(Legion::MCP::ContextCompiler).to receive(:match_tool).and_return(runner)
      expect(Legion::MCP::Observer).to receive(:record_intent_with_result).with(
        intent: 'run the example task', tool_name: runner.to_s, success: false
      )
      expect(Legion::MCP::Tools::DoAction.call(intent: 'run the example task')).to equal(receipt)
    end

    it 'records structured failures in governance audit results' do
      audit = double('audit', record: nil)
      stub_const('Legion::Audit', audit)
      Legion::Settings[:mcp][:governance][:audit_invocations] = true
      Legion::MCP::ToolGovernance.audit_invocation(tool_name: 'example.execute', identity: { user_id: 'user' }, params: {}, result: receipt)
      expect(audit).to have_received(:record).with(hash_including(detail: { param_keys: [], success: false }))
    end

    it 'preserves explicit failures returned by the task tool' do
      allow(Legion::Ingress).to receive(:run).and_return(receipt)
      response = Legion::MCP::Tools::RunTask.call(task: 'example.runner.execute')
      expect(response.error?).to be(true)
      expect(Legion::JSON.load(response.content.first[:text])).to eq(receipt)
    end
  end
end
