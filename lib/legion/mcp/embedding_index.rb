# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'timeout'
require 'legion/logging/helper'
require 'legion/mcp/utils'

module Legion
  module MCP
    module EmbeddingIndex
      extend Legion::Logging::Helper

      Snapshot = ::Data.define(:index, :embedder, :tool_count)
      EMPTY = Snapshot.new(index: {}.freeze, embedder: nil, tool_count: 0)
      private_constant :Snapshot, :EMPTY

      @snapshot = Concurrent::AtomicReference.new(EMPTY)

      # The router chooses the embedding space. The first actual document
      # establishes it, including model revision, prefixes and dimensions.
      class RoutedEmbedder
        include Legion::Logging::Helper

        attr_reader :model, :space_id, :dimensions

        def call(text, task: :document, **)
          result = task == :query ? Legion::LLM.embed(text, task: :query) : Legion::LLM.embed(text)
          return unless result.is_a?(Hash)

          vector = result[:vector]
          return unless Legion::MCP::EmbeddingIndex.valid_vector?(vector: vector)

          model = result[:model].to_s
          space = result.dig(:embedding_provenance, :space_id).to_s
          if @dimensions
            return unless @model == model && @space_id == space && @dimensions == vector.size
          else
            @dimensions = vector.size
            @model = model.dup.freeze
            @space_id = space.dup.freeze
            freeze
          end
          vector
        end
      end
      private_constant :RoutedEmbedder

      module_function

      def build_from_tool_data(tool_data = nil, embedder: default_embedder, **)
        raise ArgumentError, 'tool data or a registry reader is required' unless tool_data || block_given?

        # A fresh identity retains the last complete index for readers. Reserve
        # it before reading the registry so a concurrent reset wins publication.
        generation = @snapshot.update(&:dup)
        tool_data = yield if block_given?
        log.debug("[mcp][embedding] action=build_from_tool_data tools=#{tool_data.size} " \
                  "embedder_present=#{!embedder.nil?}")
        composites = tool_data.to_h do |tool|
          [tool[:name], build_composite(tool[:name], tool[:description], tool[:params]).freeze]
        end
        vectors = build_vectors(composites: composites, embedder: embedder, generation: generation)
        return index if vectors.empty? && embedder && !composites.empty?

        replacement = build_snapshot(composites: composites, vectors: vectors, embedder: embedder)
        @snapshot.compare_and_set(generation, replacement)
        index
      end

      def build_snapshot(composites:, vectors:, embedder:, **)
        return EMPTY if vectors.empty?

        entries = composites.filter_map do |name, text|
          vector = vectors[name]
          [name, { name: name, composite_text: text, vector: vector, built_at: Time.now.freeze }.freeze] if vector
        end
        Snapshot.new(index: entries.to_h.freeze, embedder: embedder, tool_count: composites.size)
      end
      private_class_method :build_snapshot

      def build_vectors(composites:, embedder:, generation:, **)
        return {} if composites.empty? || !embedder || !@snapshot.get.equal?(generation)

        vectors = {}
        if embedder.is_a?(RoutedEmbedder)
          name, text = composites.first
          seed = document_vector(text: text, embedder: embedder)
          return {} unless seed && @snapshot.get.equal?(generation)

          vectors[name] = seed
        end

        complete_vectors(composites: composites, embedder: embedder, generation: generation, vectors: vectors)
      end
      private_class_method :build_vectors

      def document_vector(text:, embedder:, **)
        vector = safe_embed(text, embedder)
        vector.dup.freeze if vector
      end
      private_class_method :document_vector

      def complete_vectors(composites:, embedder:, generation:, vectors:, **)
        cache = cache_keys(composites: composites, embedder: embedder)
        hits = cache.empty? ? {} : cached_vectors(keys: cache, embedder: embedder)
        vectors = hits.merge(vectors)
        writes = []
        composites.each do |name, text|
          return {} unless @snapshot.get.equal?(generation)
          next if hits.key?(name)

          vector = vectors[name] || document_vector(text: text, embedder: embedder)
          next unless vector

          vectors[name] = vector
          next if cache.empty?

          writes << { content_hash: cache.fetch(name), model: embedder.model, tool_name: name, vector: vector }
        end
        store_vectors(entries: writes) if !writes.empty? && @snapshot.get.equal?(generation)
        vectors
      end
      private_class_method :complete_vectors

      def cached_vectors(keys:, embedder:, **)
        hits = Legion::Tools::EmbeddingCache.bulk_lookup(content_hashes: keys.values.uniq, model: embedder.model)
        keys.each_with_object({}) do |(name, digest), result|
          vector = hits[digest]
          result[name] = vector.dup.freeze if valid_vector?(vector: vector, dimensions: embedder.dimensions)
        end
      rescue IOError, SystemCallError, Timeout::Error => e
        handle_exception(e, level: :warn, operation: :mcp_embedding_lookup)
        {}
      end
      private_class_method :cached_vectors

      def store_vectors(entries:, **)
        Legion::Tools::EmbeddingCache.bulk_store(entries)
      rescue IOError, SystemCallError, Timeout::Error => e
        handle_exception(e, level: :warn, operation: :mcp_embedding_store)
      end
      private_class_method :store_vectors

      def cache_keys(composites:, embedder:, **)
        # Standalone MCP and injected vector-only callables have no shared
        # cache contract. Never key them under an assumed model.
        return {} unless defined?(Legion::Tools::EmbeddingCache) && embedder.is_a?(RoutedEmbedder)
        return {} if embedder.model.empty? || embedder.space_id.empty?

        composites.transform_values { |text| Legion::Tools::EmbeddingCache.content_hash("#{embedder.space_id}\0#{text}") }
      end
      private_class_method :cache_keys

      def valid_vector?(vector:, dimensions: nil, **)
        Legion::MCP::Utils.valid_vector?(vector: vector, dimensions: dimensions)
      end

      def embed(text:, task:, **)
        safe_embed(text, embedder, task: task)
      end

      def semantic_match(intent, limit: 5, **options)
        current = @snapshot.get
        snapshot = current.index
        return [] if snapshot.empty?

        intent_vec = safe_embed(intent, options.fetch(:embedder, current.embedder), task: :query)
        return [] unless intent_vec

        log.debug("[mcp][embedding] action=semantic_match index_size=#{snapshot.size} limit=#{limit}")

        scores = snapshot.values.filter_map do |entry|
          next unless entry[:vector].length == intent_vec.length

          { name: entry[:name], score: cosine_similarity(intent_vec, entry[:vector]) }
        end

        scores.sort_by { |s| -s[:score] }.first(limit)
      end

      def cosine_similarity(vec_a, vec_b)
        Legion::MCP::Utils.cosine_similarity(vec_a: vec_a, vec_b: vec_b)
      end

      def entry(tool_name)
        index[tool_name]
      end

      def size
        index.size
      end

      def populated?
        !index.empty?
      end

      def coverage
        current = @snapshot.get
        return 0.0 if current.tool_count.zero?

        current.index.size.fdiv(current.tool_count)
      end

      def reset!(**)
        @snapshot.set(EMPTY)
        EMPTY.index
      end

      def index = @snapshot.get.index

      def embedder = @snapshot.get.embedder

      def build_composite(name, description, params)
        parts = [name, '--', description]
        parts << "Params: #{params.join(', ')}" unless params.empty?
        parts.join(' ')
      end

      def safe_embed(text, embedder, task: :document, **)
        return unless embedder

        return embedder.call(text, task: task) if embedder.is_a?(RoutedEmbedder)

        parameters = embedder.is_a?(Proc) ? embedder.parameters : embedder.method(:call).parameters
        accepts_task = parameters.any? { |type, name| type == :keyrest || (%i[key keyreq].include?(type) && name == :task) }
        vector = accepts_task ? embedder.call(text, task: task) : embedder.call(text)
        vector if valid_vector?(vector: vector)
      rescue NameError, TypeError, ArgumentError, FrozenError
        raise
      rescue StandardError => e
        handle_exception(e, level: :warn, operation: :mcp_embed)
        nil
      end

      def default_embedder(**)
        return unless defined?(Legion::LLM.started?) && Legion::LLM.started?

        RoutedEmbedder.new
      end
    end
  end
end
