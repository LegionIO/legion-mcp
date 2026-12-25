# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp'
require 'legion/mcp/tier_router'

RSpec.describe 'EmbeddingIndex integration' do
  before(:each) do
    Legion::MCP::EmbeddingIndex.reset!
    Legion::MCP::ContextCompiler.reset!
  end

  after(:each) do
    Legion::MCP::EmbeddingIndex.reset!
  end

  describe 'Server.populate_embedding_index' do
    it 'responds to populate_embedding_index' do
      expect(Legion::MCP::Server).to respond_to(:populate_embedding_index)
    end

    it 'populates the index from ContextCompiler tool_index' do
      fake_embedder = ->(text) { ('a'..'z').map { |c| text.downcase.count(c).to_f } }
      Legion::MCP::Server.populate_embedding_index(embedder: fake_embedder)
      expect(Legion::MCP::EmbeddingIndex.size).to eq(Legion::MCP::ContextCompiler.tool_index.size)
    end

    it 'does not republish a superseded catalog on the next embedding pass' do
      compiler = Legion::MCP::ContextCompiler
      index = Legion::MCP::EmbeddingIndex
      entered = Queue.new
      resume = Queue.new
      catalog = 'previous'
      allow(compiler).to receive(:build_tool_index) do
        name = catalog
        if name == 'previous'
          entered << true
          resume.pop(timeout: 3)
        end
        { name => { name: name, description: 'Query status', params: [] } }
      end
      embedder = ->(_text) { [1.0, 0.0] }

      stale = Thread.new { Legion::MCP::Server.populate_embedding_index(embedder: embedder) }
      expect(entered.pop(timeout: 2)).to be(true)
      compiler.reset!
      catalog = 'current'
      resume << true
      expect(stale.join(2)).to equal(stale)
      expect(index).not_to be_populated
      Legion::MCP::Server.populate_embedding_index(embedder: embedder)
      expect(index.entry('current')).not_to be_nil
      expect(index.entry('previous')).to be_nil
    ensure
      resume&.push(true)
      stale&.join(3)
    end

    it 'leaves index empty when embedder is nil' do
      Legion::MCP::Server.populate_embedding_index(embedder: nil)
      expect(Legion::MCP::EmbeddingIndex.size).to eq(0)
    end

    it 'stores vectors for each tool' do
      fake_embedder = ->(text) { ('a'..'z').map { |c| text.downcase.count(c).to_f } }
      Legion::MCP::Server.populate_embedding_index(embedder: fake_embedder)
      first_tool_name = Legion::MCP::Server.tool_registry.first.tool_name
      entry = Legion::MCP::EmbeddingIndex.entry(first_tool_name)
      expect(entry).not_to be_nil
      expect(entry[:vector]).to be_an(Array)
    end

    it 'populates all tools from Server.tool_registry' do
      fake_embedder = ->(text) { ('a'..'z').map { |c| text.downcase.count(c).to_f } }
      Legion::MCP::Server.populate_embedding_index(embedder: fake_embedder)
      expect(Legion::MCP::EmbeddingIndex.size).to eq(Legion::MCP::Server.tool_registry.size)
    end
  end

  it 'keeps observer and tier routing on a complete embedding snapshot across rebuild and reset' do
    index = Legion::MCP::EmbeddingIndex
    store = Legion::MCP::Patterns::Store
    tools = [{ name: 'sample', description: 'Query status', params: [] }]
    entered = Queue.new
    release = Queue.new
    allow(store).to receive(:lookup_semantic) { |vector, **| vector }
    index.build_from_tool_data(tools, embedder: ->(_text) { [1.0, 0.0] })
    next_embedder = lambda do |text|
      if text.include?('Query status')
        entered << true
        release.pop(timeout: 3)
      end
      [0.0, 1.0]
    end

    building = Thread.new { index.build_from_tool_data(tools, embedder: next_embedder) }
    expect(entered.pop(timeout: 2)).to be(true)
    read = lambda do
      [Legion::MCP::Observer.try_embed('sample'), Legion::MCP::TierRouter.try_semantic_lookup('sample')]
    end
    reader = Thread.new { read.call }
    expect(reader.join(1)).to equal(reader)
    expect(reader.value).to eq([[1.0, 0.0], [1.0, 0.0]])
    release << true
    expect(building.join(2)).to equal(building)
    expect(read.call).to eq([[0.0, 1.0], [0.0, 1.0]])
    index.reset!
    expect(read.call).to eq([nil, nil])
  ensure
    release&.push(true)
    building&.join(3)
    reader&.join(3)
  end

  describe 'ContextCompiler semantic integration' do
    it 'uses embeddings for match_tools when index is populated' do
      fake_embedder = ->(text) { ('a'..'z').map { |c| text.downcase.count(c).to_f } }
      Legion::MCP::Server.populate_embedding_index(embedder: fake_embedder)

      results = Legion::MCP::ContextCompiler.match_tools('execute a function', limit: 5)
      expect(results).not_to be_empty
      expect(results.first[:score]).to be > 0
    end

    it 'falls back to keyword matching when index is empty' do
      results = Legion::MCP::ContextCompiler.match_tools('run task', limit: 5)
      expect(results).not_to be_empty
    end

    it 'returns results with blended scores when index populated' do
      fake_embedder = ->(text) { ('a'..'z').map { |c| text.downcase.count(c).to_f } }
      Legion::MCP::Server.populate_embedding_index(embedder: fake_embedder)

      results = Legion::MCP::ContextCompiler.match_tools('list all extensions', limit: 10)
      expect(results.first[:score]).to be_a(Float)
    end
  end
end
