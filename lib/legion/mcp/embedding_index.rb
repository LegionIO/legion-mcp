# frozen_string_literal: true

require 'timeout'
require 'legion/logging/helper'

module Legion
  module MCP
    module EmbeddingIndex
      extend Legion::Logging::Helper

      @mutex = Mutex.new
      @index = {}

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
            @model = model
            @space_id = space
          end
          vector
        end
      end
      private_constant :RoutedEmbedder

      module_function

      def build_from_tool_data(tool_data, embedder: default_embedder, **)
        log.debug("[mcp][embedding] action=build_from_tool_data tools=#{tool_data.size} " \
                  "embedder_present=#{!embedder.nil?}")
        composites = tool_data.to_h do |tool|
          [tool[:name], build_composite(tool[:name], tool[:description], tool[:params])]
        end
        mutex.synchronize do
          vectors = build_vectors(composites: composites, embedder: embedder)
          entries = composites.filter_map do |name, text|
            vector = vectors[name]
            [name, { name: name, composite_text: text, vector: vector, built_at: Time.now }] if vector
          end
          @embedder = embedder
          @index = entries.to_h
        end
      end

      def build_vectors(composites:, embedder:, **)
        return {} if composites.empty? || !embedder

        vectors = {}
        if embedder.is_a?(RoutedEmbedder)
          name, text = composites.first
          seed = safe_embed(text, embedder)
          return {} unless seed

          vectors[name] = seed
        end

        cache = cache_keys(composites: composites, embedder: embedder)
        hits = cache.empty? ? {} : cached_vectors(keys: cache, embedder: embedder)
        vectors = hits.merge(vectors)
        writes = []
        composites.each do |name, text|
          next if hits.key?(name)

          vector = vectors[name] || safe_embed(text, embedder)
          next unless vector

          vectors[name] = vector
          next if cache.empty?

          writes << { content_hash: cache.fetch(name), model: embedder.model, tool_name: name, vector: vector }
        end
        store_vectors(entries: writes) unless writes.empty?
        vectors
      end
      private_class_method :build_vectors

      def cached_vectors(keys:, embedder:, **)
        hits = Legion::Tools::EmbeddingCache.bulk_lookup(content_hashes: keys.values.uniq, model: embedder.model)
        keys.each_with_object({}) do |(name, digest), result|
          vector = hits[digest]
          result[name] = vector if valid_vector?(vector: vector, dimensions: embedder.dimensions)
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
        vector.is_a?(Array) && !vector.empty? && (!dimensions || dimensions == vector.length) &&
          vector.all? { |value| value.is_a?(Numeric) && value.real? && value.finite? } && vector.any?(&:nonzero?)
      end

      def semantic_match(intent, limit: 5, **options)
        snapshot, embedder = mutex.synchronize { [index, options.fetch(:embedder, @embedder)] }
        return [] if snapshot.empty?

        intent_vec = safe_embed(intent, embedder, task: :query)
        return [] unless intent_vec

        log.debug("[mcp][embedding] action=semantic_match index_size=#{snapshot.size} limit=#{limit}")

        scores = snapshot.values.filter_map do |entry|
          next unless entry[:vector].length == intent_vec.length

          { name: entry[:name], score: cosine_similarity(intent_vec, entry[:vector]) }
        end

        scores.sort_by { |s| -s[:score] }.first(limit)
      end

      def cosine_similarity(vec_a, vec_b)
        dot = vec_a.zip(vec_b).sum { |a, b| a * b }
        mag_a = Math.sqrt(vec_a.sum { |x| x**2 })
        mag_b = Math.sqrt(vec_b.sum { |x| x**2 })
        return 0.0 if mag_a.zero? || mag_b.zero?

        dot / (mag_a * mag_b)
      end

      def entry(tool_name)
        mutex.synchronize { index[tool_name] }
      end

      def size
        mutex.synchronize { index.size }
      end

      def populated?
        mutex.synchronize { !index.empty? }
      end

      def coverage
        mutex.synchronize do
          return 0.0 if index.empty?

          with_vectors = index.values.count { |e| e[:vector] }
          with_vectors.to_f / index.size
        end
      end

      def reset!(**)
        mutex.synchronize do
          @embedder = nil
          @index = {}
        end
      end

      def index = @index

      def mutex = @mutex

      def build_composite(name, description, params)
        parts = [name, '--', description]
        parts << "Params: #{params.join(', ')}" unless params.empty?
        parts.join(' ')
      end

      def safe_embed(text, embedder, task: :document, **)
        return unless embedder

        return embedder.call(text, task: task) if embedder.is_a?(RoutedEmbedder)

        vector = embedder.call(text)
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
