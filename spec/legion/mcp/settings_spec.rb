# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp/settings'

RSpec.describe Legion::MCP::Settings do
  it 'enables self-generation in the separate codegen defaults' do
    expect(described_class.codegen.dig(:self_generate, :enabled)).to be true
    expect(described_class.default).not_to have_key(:codegen)
    expect(described_class.default.dig(:auth, :enabled)).to be false
    expect(described_class.default.dig(:auth, :require_auth)).to be false
  end

  it 'preserves an explicit self-generation opt-out when registering defaults again' do
    original_codegen = Legion::Settings[:codegen]
    Legion::Settings.loader.settings[:codegen] = { self_generate: { enabled: false } }

    load File.expand_path('../../../lib/legion/mcp/settings.rb', __dir__)

    expect(Legion::Settings.dig(:codegen, :self_generate, :enabled)).to be false
    expect(Legion::MCP::SelfGenerate.enabled?).to be false
    expect(Legion::MCP::SelfGenerate.run_cycle).to eq(success: false, reason: :disabled)
  ensure
    Legion::Settings.loader.settings[:codegen] = original_codegen
  end

  it 'preserves configured deferral when registering library defaults again' do
    Legion::Settings[:mcp][:deferred_loading][:enabled] = false

    load File.expand_path('../../../lib/legion/mcp/settings.rb', __dir__)

    tool = Class.new(MCP::Tool) do
      tool_name 'settings.configured'
      description 'Configured tool'
      input_schema(properties: {})
    end
    expect(Legion::MCP::DeferredRegistry.deferred?(tool)).to be false
  end
end
