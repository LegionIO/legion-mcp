# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'legion/mcp/embedding_index'

RSpec.describe Legion::MCP::EmbeddingIndex do
  let(:fake_embedder) do
    ->(text) { ('a'..'z').map { |c| text.downcase.count(c).to_f } }
  end

  let(:tool_data) do
    [
      { name: 'legion.run_task',      description: 'Execute a Legion task using dot notation.', params: %w[task params] },
      { name: 'legion.list_tasks',    description: 'List all tasks with optional filtering.',   params: %w[limit]       },
      { name: 'legion.get_status',    description: 'Get Legion service health status.', params: [] }
    ]
  end

  before(:each) do
    described_class.reset!
  end

  # ---------------------------------------------------------------------------
  # build_from_tool_data
  # ---------------------------------------------------------------------------

  describe 'the host tool cache' do
    let(:cache) { Class.new }
    let(:llm) { Module.new }
    let(:saved) { {} }
    let(:served) { [] }
    let(:identity) { { model: 'embedding-one', embedding_provenance: { space_id: 'space-1' } } }

    before do
      stub_const('Legion::Tools::EmbeddingCache', cache)
      stub_const('Legion::LLM', llm)
      allow(llm).to receive(:started?).and_return(true)
      allow(llm).to receive(:embed) do |text, task: :document|
        served << [task, text]
        identity.merge(vector: [text.size.to_f, 1.0])
      end
      allow(cache).to receive(:content_hash) { |text| Digest::SHA256.hexdigest(text) }
      allow(cache).to receive(:bulk_lookup) do |content_hashes:, model:|
        saved.fetch(model, {}).slice(*content_hashes)
      end
      allow(cache).to receive(:bulk_store) do |entries|
        expect(entries).to be_an(Array)
        entries.each do |entry|
          expect(entry.keys).to contain_exactly(:content_hash, :tool_name, :model, :vector)
          (saved[entry.fetch(:model)] ||= {})[entry.fetch(:content_hash)] = entry.fetch(:vector)
        end
      end
    end

    it 'uses the first real document to identify the space, then looks up hashes and only stores misses' do
      described_class.build_from_tool_data(tool_data)
      expect(served.size).to eq(3)
      expect(cache).to have_received(:bulk_lookup).with(content_hashes: saved.fetch('embedding-one').keys, model: 'embedding-one')
      expect(cache).to have_received(:bulk_store).with(tool_data.map { |row| hash_including(tool_name: row[:name]) })
      prior = described_class.entry('legion.get_status')[:vector]

      described_class.reset!
      served.clear
      described_class.build_from_tool_data(tool_data)
      expect(served).to eq([[:document, described_class.entry('legion.run_task')[:composite_text]]])
      expect(described_class.entry('legion.get_status')[:vector]).to eq(prior)
      expect(cache).to have_received(:bulk_store).once
      expect(described_class.semantic_match('status')).not_to be_empty
      expect(served.last).to eq([:query, 'status'])
    end

    it 'rebuilds changed inputs and drops tools removed from the registered set' do
      described_class.build_from_tool_data(tool_data)
      served.clear
      subset = [tool_data.first, tool_data[1].merge(params: ['different'])]
      described_class.build_from_tool_data(subset)
      expect(served.size).to eq(2)
      expect(served.last.last).to include('different')
      expect(described_class.entry('legion.get_status')).to be_nil
    end

    it 'separates two revisions of a model even when the vector widths agree' do
      described_class.build_from_tool_data(tool_data)
      identity[:embedding_provenance] = { space_id: 'space-2' }
      expect(described_class.semantic_match('status')).to be_empty
      served.clear
      described_class.build_from_tool_data(tool_data)
      expect(served.size).to eq(3)
      expect(saved.fetch('embedding-one').size).to eq(6)
    end

    it 'repairs bad cache values without mixing widths or nonfinite numbers' do
      described_class.build_from_tool_data(tool_data)
      vectors = saved.fetch('embedding-one')
      keys = vectors.keys
      vectors[keys[1]] = [1.0]
      vectors[keys[2]] = [0.0, Float::NAN]
      served.clear
      described_class.build_from_tool_data(tool_data)
      expect(served.size).to eq(3)
      expect(vectors.values).to all(satisfy { |v| v.size == 2 && v.all?(&:finite?) })
    end

    it 'keeps anonymous injected vectors out of the host cache' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      expect(cache).not_to have_received(:bulk_lookup)
      expect(cache).not_to have_received(:bulk_store)
      expect(described_class.size).to eq(3)
    end

    it 'uses keyword discovery on an unavailable first routed result' do
      allow(llm).to receive(:embed).and_return({ error: :unavailable })
      described_class.build_from_tool_data(tool_data)
      expect(described_class).not_to be_populated
      expect(llm).to have_received(:embed).once
      expect(cache).not_to have_received(:bulk_store)
    end

    it 'continues with valid vectors if an optional cache operation fails' do
      allow(cache).to receive(:bulk_lookup).and_raise(IOError, 'offline')
      allow(cache).to receive(:bulk_store).and_raise(IOError, 'offline')
      allow(described_class).to receive(:handle_exception)
      described_class.build_from_tool_data(tool_data)
      expect(described_class.size).to eq(3)
      expect(described_class).to have_received(:handle_exception).with(an_instance_of(IOError), level: :warn, operation: :mcp_embedding_lookup)
      expect(described_class).to have_received(:handle_exception).with(an_instance_of(IOError), level: :warn, operation: :mcp_embedding_store)
    end

    it 'propagates a broken host cache API' do
      allow(cache).to receive(:bulk_lookup).and_raise(ArgumentError, 'bad signature')
      expect { described_class.build_from_tool_data(tool_data) }.to raise_error(ArgumentError, 'bad signature')
    end

    it 'cancels remaining model work when the registry resets during cache lookup' do
      allow(cache).to receive(:bulk_lookup) do
        described_class.reset!
        {}
      end
      described_class.build_from_tool_data(tool_data)
      expect(llm).to have_received(:embed).once
      expect(cache).not_to have_received(:bulk_store)
      expect(described_class).not_to be_populated
    end

    it 'does not publish a completed index after a reset during cache storage' do
      allow(cache).to receive(:bulk_store) { described_class.reset! }
      described_class.build_from_tool_data(tool_data)
      expect(cache).to have_received(:bulk_store).once
      expect(described_class.index).to be_empty
      expect(described_class.embedder).to be_nil
    end
  end

  describe 'snapshot publication' do
    it 'serves the previous snapshot during a slow build and lets a newer build win' do
      described_class.build_from_tool_data(tool_data.first(1), embedder: fake_embedder)
      pending = Fiber.new do
        described_class.build_from_tool_data(tool_data, embedder: ->(_text) { Fiber.yield(:embedding) })
      end
      expect(pending.resume).to eq(:embedding)
      expect(described_class.size).to eq(1)
      expect(described_class.coverage).to eq(1.0)
      expect(described_class.embedder).to equal(fake_embedder)
      expect(described_class.semantic_match('task').map { |row| row[:name] }).to eq(['legion.run_task'])

      replacement = ->(_text) { [1.0] }
      described_class.build_from_tool_data(tool_data.last(1), embedder: replacement)
      pending.resume([1.0, 0.0])
      expect(pending).not_to be_alive
      expect(described_class.embedder).to equal(replacement)
      expect(described_class.semantic_match('status')).to eq([{ name: 'legion.get_status', score: 1.0 }])
    end

    it 'retires the older build even while its replacement is still embedding' do
      described_class.build_from_tool_data(tool_data.first(1), embedder: fake_embedder)
      old, replacement = tool_data.drop(1).map do |tool|
        Fiber.new { described_class.build_from_tool_data([tool], embedder: ->(_text) { Fiber.yield(:embedding) }) }
      end
      expect(old.resume).to eq(:embedding)
      expect(replacement.resume).to eq(:embedding)
      old.resume([2.0])
      expect(described_class.index.keys).to eq(['legion.run_task'])
      expect(described_class.embedder).to equal(fake_embedder)
      replacement.resume([3.0])
      expect(described_class.index.keys).to eq(['legion.get_status'])
    end

    it 'invalidates a registry read that spans a reset before calling the embedder' do
      expect(fake_embedder).not_to receive(:call)
      described_class.build_from_tool_data(embedder: fake_embedder) do
        described_class.reset!
        tool_data
      end
      expect(described_class).not_to be_populated
    end

    it 'preserves the last good snapshot on a failed rebuild and clears it for an empty catalog' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      previous = described_class.index
      described_class.build_from_tool_data(tool_data, embedder: ->(_text) { nil })
      expect(described_class.index).to equal(previous)
      expect(described_class.embedder).to equal(fake_embedder)

      described_class.build_from_tool_data([], embedder: fake_embedder)
      expect(described_class).not_to be_populated
      expect(described_class.embedder).to be_nil
    end

    it 'keeps each query on one snapshot when its embedder triggers a replacement' do
      embedder = lambda do |text|
        described_class.build_from_tool_data(tool_data.last(1), embedder: fake_embedder) if text == 'query'
        [1.0]
      end
      described_class.build_from_tool_data(tool_data.first(1), embedder: embedder)
      expect(described_class.semantic_match('query')).to eq([{ name: 'legion.run_task', score: 1.0 }])
      expect(described_class.index.keys).to eq(['legion.get_status'])
    end

    it 'publishes immutable entries without taking ownership of caller buffers' do
      name = +'legion.mutable'
      vector = [2.0]
      described_class.build_from_tool_data([tool_data.first.merge(name: name)], embedder: ->(_text) { vector })
      name.replace('renamed')
      vector[0] = 3.0
      entry = described_class.entry('legion.mutable')
      expect(described_class.index).to be_frozen
      expect(entry).to be_frozen
      expect(entry.values).to all(be_frozen)
      expect(entry[:vector]).to eq([2.0])
    end
  end

  describe '.build_from_tool_data' do
    it 'populates the index with correct size' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      expect(described_class.size).to eq(3)
    end

    it 'builds correct composite text that includes name' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      entry = described_class.entry('legion.run_task')
      expect(entry[:composite_text]).to include('legion.run_task')
    end

    it 'builds correct composite text that includes description' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      entry = described_class.entry('legion.run_task')
      expect(entry[:composite_text]).to include('Execute a Legion task using dot notation.')
    end

    it 'builds correct composite text that includes params' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      entry = described_class.entry('legion.run_task')
      expect(entry[:composite_text]).to include('task')
      expect(entry[:composite_text]).to include('params')
    end

    it 'omits Params section from composite when params is empty' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      entry = described_class.entry('legion.get_status')
      expect(entry[:composite_text]).not_to include('Params:')
    end

    it 'stores embedding vectors in index entries' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      entry = described_class.entry('legion.run_task')
      expect(entry[:vector]).to be_an(Array)
      expect(entry[:vector]).not_to be_empty
    end

    it 'skips entries when embedder returns nil' do
      nil_embedder = ->(_text) {}
      described_class.build_from_tool_data(tool_data, embedder: nil_embedder)
      expect(described_class.size).to eq(0)
    end

    it 'skips entries when embedder returns an empty array' do
      empty_embedder = ->(_text) { [] }
      described_class.build_from_tool_data(tool_data, embedder: empty_embedder)
      expect(described_class.size).to eq(0)
    end

    it 'stores built_at timestamp on each entry' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      entry = described_class.entry('legion.list_tasks')
      expect(entry[:built_at]).to be_a(Time)
    end
  end

  # ---------------------------------------------------------------------------
  # semantic_match
  # ---------------------------------------------------------------------------

  describe '.semantic_match' do
    before do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
    end

    it 'returns scored matches sorted by score descending' do
      results = described_class.semantic_match('list all tasks', embedder: fake_embedder)
      scores = results.map { |r| r[:score] }
      expect(scores).to eq(scores.sort.reverse)
    end

    it 'returns hashes with :name and :score keys' do
      results = described_class.semantic_match('run task', embedder: fake_embedder)
      results.each do |r|
        expect(r).to have_key(:name)
        expect(r).to have_key(:score)
      end
    end

    it 'respects the limit parameter' do
      results = described_class.semantic_match('task', embedder: fake_embedder, limit: 2)
      expect(results.length).to be <= 2
    end

    it 'returns at most 5 results by default' do
      large_data = Array.new(10) do |i|
        { name: "legion.tool_#{i}", description: "Tool number #{i} does something.", params: [] }
      end
      described_class.reset!
      described_class.build_from_tool_data(large_data, embedder: fake_embedder)
      results = described_class.semantic_match('tool does something', embedder: fake_embedder)
      expect(results.length).to be <= 5
    end

    it 'returns empty array when index is empty' do
      described_class.reset!
      results = described_class.semantic_match('run task', embedder: fake_embedder)
      expect(results).to eq([])
    end

    it 'returns empty array when embedder returns nil' do
      nil_embedder = ->(_text) {}
      results = described_class.semantic_match('run task', embedder: nil_embedder)
      expect(results).to eq([])
    end

    it 'returns empty array when embedder is nil' do
      results = described_class.semantic_match('run task', embedder: nil)
      expect(results).to eq([])
    end
  end

  # ---------------------------------------------------------------------------
  # cosine_similarity
  # ---------------------------------------------------------------------------

  describe '.cosine_similarity' do
    it 'returns 1.0 for identical vectors' do
      vec = [1.0, 2.0, 3.0]
      expect(described_class.cosine_similarity(vec, vec)).to be_within(1e-10).of(1.0)
    end

    it 'returns 0.0 for orthogonal vectors' do
      vec_a = [1.0, 0.0, 0.0]
      vec_b = [0.0, 1.0, 0.0]
      expect(described_class.cosine_similarity(vec_a, vec_b)).to be_within(1e-10).of(0.0)
    end

    it 'returns 0.0 for a zero vector (vec_a)' do
      vec_a = [0.0, 0.0, 0.0]
      vec_b = [1.0, 2.0, 3.0]
      expect(described_class.cosine_similarity(vec_a, vec_b)).to eq(0.0)
    end

    it 'returns 0.0 for a zero vector (vec_b)' do
      vec_a = [1.0, 2.0, 3.0]
      vec_b = [0.0, 0.0, 0.0]
      expect(described_class.cosine_similarity(vec_a, vec_b)).to eq(0.0)
    end

    it 'returns a value between -1 and 1' do
      vec_a = [3.0, 1.0, 4.0, 1.0, 5.0]
      vec_b = [2.0, 7.0, 1.0, 8.0, 2.0]
      result = described_class.cosine_similarity(vec_a, vec_b)
      expect(result).to be >= -1.0
      expect(result).to be <= 1.0
    end

    it 'returns -1.0 for opposite vectors' do
      vec_a = [1.0, 0.0]
      vec_b = [-1.0, 0.0]
      expect(described_class.cosine_similarity(vec_a, vec_b)).to be_within(1e-10).of(-1.0)
    end
  end

  # ---------------------------------------------------------------------------
  # size, populated?, coverage
  # ---------------------------------------------------------------------------

  describe '.size' do
    it 'returns 0 when index is empty' do
      expect(described_class.size).to eq(0)
    end

    it 'returns correct count after build' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      expect(described_class.size).to eq(3)
    end
  end

  describe '.populated?' do
    it 'returns false when index is empty' do
      expect(described_class.populated?).to be false
    end

    it 'returns true after building with valid tool data' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      expect(described_class.populated?).to be true
    end
  end

  describe '.coverage' do
    it 'returns 0.0 when index is empty' do
      expect(described_class.coverage).to eq(0.0)
    end

    it 'returns 1.0 when all entries have vectors' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      expect(described_class.coverage).to eq(1.0)
    end

    it 'returns a fractional ratio when only some entries have vectors' do
      tools = tool_data + [{ name: 'legion.no_vector', description: 'No vector tool', params: [] }]
      embedder = ->(text) { fake_embedder.call(text) unless text.start_with?('legion.no_vector') }
      described_class.build_from_tool_data(tools, embedder: embedder)
      expect(described_class.size).to eq(3)
      expect(described_class.entry('legion.no_vector')).to be_nil
      expect(described_class.coverage).to be_within(0.01).of(0.75)
    end
  end

  # ---------------------------------------------------------------------------
  # reset!
  # ---------------------------------------------------------------------------

  describe '.reset!' do
    it 'clears the index' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      described_class.reset!
      expect(described_class.size).to eq(0)
    end

    it 'makes populated? return false after clearing' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      described_class.reset!
      expect(described_class.populated?).to be false
    end
  end

  # ---------------------------------------------------------------------------
  # entry
  # ---------------------------------------------------------------------------

  describe '.entry' do
    it 'returns nil for an unknown tool name' do
      expect(described_class.entry('legion.nonexistent')).to be_nil
    end

    it 'returns the correct entry hash for a known tool' do
      described_class.build_from_tool_data(tool_data, embedder: fake_embedder)
      result = described_class.entry('legion.run_task')
      expect(result).to be_a(Hash)
      expect(result[:name]).to eq('legion.run_task')
    end
  end

  # ---------------------------------------------------------------------------
  # default_embedder
  # ---------------------------------------------------------------------------

  describe '.default_embedder' do
    it 'returns nil when Legion::LLM is not defined' do
      hide_const('Legion::LLM') if defined?(Legion::LLM)
      expect(described_class.default_embedder).to be_nil
    end

    it 'returns nil when Legion::LLM does not respond to started?' do
      stub_const('Legion::LLM', Module.new)
      expect(described_class.default_embedder).to be_nil
    end

    it 'returns nil when Legion::LLM.started? is false' do
      llm = Module.new do
        def self.started?
          false
        end
      end
      stub_const('Legion::LLM', llm)
      expect(described_class.default_embedder).to be_nil
    end

    it 'returns a callable lambda when Legion::LLM is started' do
      llm = Module.new do
        def self.started?
          true
        end

        def self.embed(_text)
          { vector: [0.1, 0.2, 0.3] }
        end
      end
      stub_const('Legion::LLM', llm)
      embedder = described_class.default_embedder
      expect(embedder).to respond_to(:call)
      expect(embedder.call('hello')).to eq([0.1, 0.2, 0.3])
    end
  end

  # ---------------------------------------------------------------------------
  # safe_embed
  # ---------------------------------------------------------------------------

  describe '.safe_embed' do
    it 'returns nil when embedder is nil' do
      expect(described_class.safe_embed('hello', nil)).to be_nil
    end

    it 'returns the vector array on success' do
      result = described_class.safe_embed('hello', fake_embedder)
      expect(result).to be_an(Array)
      expect(result.length).to eq(26)
    end

    it 'rescues StandardError and returns nil' do
      exploding_embedder = ->(_text) { raise StandardError, 'embed failed' }
      expect(described_class.safe_embed('hello', exploding_embedder)).to be_nil
    end

    it 'returns nil when embedder returns a non-Array' do
      bad_embedder = ->(_text) { 'not an array' }
      expect(described_class.safe_embed('hello', bad_embedder)).to be_nil
    end

    it 'returns nil when embedder returns an empty array' do
      empty_embedder = ->(_text) { [] }
      expect(described_class.safe_embed('hello', empty_embedder)).to be_nil
    end
  end

  # ---------------------------------------------------------------------------
  # build_composite
  # ---------------------------------------------------------------------------

  describe '.build_composite' do
    it 'joins name, separator, and description' do
      result = described_class.build_composite('legion.test', 'A test tool.', [])
      expect(result).to eq('legion.test -- A test tool.')
    end

    it 'appends params line when params are present' do
      result = described_class.build_composite('legion.test', 'A test tool.', %w[foo bar])
      expect(result).to include('Params: foo, bar')
    end

    it 'omits params line when params are empty' do
      result = described_class.build_composite('legion.test', 'A test tool.', [])
      expect(result).not_to include('Params:')
    end
  end
end
