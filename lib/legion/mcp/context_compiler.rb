# frozen_string_literal: true

require_relative 'embedding_index'

module Legion
  module MCP
    module ContextCompiler
      extend Legion::Logging::Helper

      CATEGORIES = {
        tasks:         {
          tools:   %w[legion.run_task legion.list_tasks legion.get_task legion.delete_task legion.get_task_logs],
          summary: 'Create, list, query, and delete tasks. Run functions via dot-notation task identifiers.'
        },
        chains:        {
          tools:   %w[legion.list_chains legion.create_chain legion.update_chain legion.delete_chain],
          summary: 'Manage task chains - ordered sequences of tasks that execute in series.'
        },
        relationships: {
          tools:   %w[legion.list_relationships legion.create_relationship legion.update_relationship
                      legion.delete_relationship],
          summary: 'Manage trigger-action relationships between functions.'
        },
        extensions:    {
          tools:   %w[legion.list_extensions legion.get_extension legion.enable_extension
                      legion.disable_extension],
          summary: 'Manage LEX extensions - list installed, inspect details, enable/disable.'
        },
        schedules:     {
          tools:   %w[legion.list_schedules legion.create_schedule legion.update_schedule legion.delete_schedule],
          summary: 'Manage scheduled tasks - cron-style recurring task execution.'
        },
        workers:       {
          tools:   %w[legion.list_workers legion.show_worker legion.worker_lifecycle legion.worker_costs],
          summary: 'Manage digital workers - list, inspect, lifecycle transitions, cost tracking.'
        },
        rbac:          {
          tools:   %w[legion.rbac_check legion.rbac_assignments legion.rbac_grants],
          summary: 'Role-based access control - check permissions, view assignments and grants.'
        },
        status:        {
          tools:   %w[legion.get_status legion.get_config legion.team_summary legion.routing_stats],
          summary: 'System status, configuration, team overview, and routing statistics.'
        },
        describe:      {
          tools:   %w[legion.describe_runner],
          summary: 'Inspect a specific runner function - parameters, return type, metadata.'
        },
        knowledge:     {
          tools:   %w[legion.query_knowledge legion.knowledge_health legion.knowledge_context legion.absorb],
          summary: 'Knowledge base operations - query, health, context retrieval, content absorption.'
        },
        mesh:          {
          tools:   %w[legion.ask_peer legion.list_peers legion.notify_peer legion.broadcast_peers
                      legion.mesh_status],
          summary: 'Agent mesh communication - peer queries, notifications, broadcasts, and topology.'
        },
        mind_growth:   {
          tools:   %w[legion.mind_growth_status legion.mind_growth_propose legion.mind_growth_approve
                      legion.mind_growth_build_queue legion.mind_growth_cognitive_profile
                      legion.mind_growth_health],
          summary: 'Cognitive growth - proposals, approvals, build queue, profiling, fitness scores.'
        },
        prompts:       {
          tools:   %w[legion.prompt_list legion.prompt_show legion.prompt_run],
          summary: 'Prompt template management - list, view, and render prompt templates.'
        },
        datasets:      {
          tools:   %w[legion.dataset_list legion.dataset_show legion.experiment_results],
          summary: 'Dataset and experiment browsing - list datasets, view rows, compare results.'
        },
        evals:         {
          tools:   %w[legion.eval_list legion.eval_run legion.eval_results],
          summary: 'Evaluation management - list evaluators, run evaluations, view results.'
        },
        skills:        {
          tools:   %w[legion.skill.list legion.skill.describe legion.skill.invoke legion.skill.cancel],
          summary: 'Skill management - list, describe, invoke, and cancel LLM skills.'
        },
        meta:          {
          tools:   %w[legion.do legion.tools legion.plan_action legion.structural_index],
          summary: 'Meta-tools - natural language routing, tool discovery, planning, structural index.'
        }
      }.freeze

      module_function

      # Returns a compressed summary of all categories with tool counts and tool name lists.
      # Merges CATEGORIES (hardcoded fallback) with any categories declared via the definition DSL
      # (mcp_category: on dynamically discovered tool classes).
      # @return [Array<Hash>] array of { category:, summary:, tool_count:, tools: }
      def compressed_catalog(tools: Legion::MCP::Server.tool_registry, **)
        names = tools.map(&:tool_name)
        merged_categories(tools: tools).map do |category, config|
          tool_names = config[:tools] & names
          {
            category:   category,
            summary:    config[:summary],
            tool_count: tool_names.length,
            tools:      tool_names
          }
        end
      end

      # Returns tools for a specific category, filtered to only those present in Server.tool_registry.
      # Checks CATEGORIES (hardcoded fallback) as well as definition-declared mcp_category on tool classes.
      # @param category_sym [Symbol] one of the CATEGORIES keys (or a definition-declared category)
      # @return [Hash, nil] { category:, summary:, tools: [{ name:, description:, params: }] } or nil
      def category_tools(category_sym, tools: Legion::MCP::Server.tool_registry, **)
        config = merged_categories(tools: tools)[category_sym]
        return nil unless config

        index = build_tool_index(tools: tools)
        tools = config[:tools].filter_map { |name| index[name] }
        return nil if tools.empty?

        {
          category: category_sym,
          summary:  config[:summary],
          tools:    tools
        }
      end

      # Builds a merged category map: CATEGORIES constant as fallback, augmented by tool classes
      # that declare mcp_category: via the definition DSL.
      # @return [Hash<Symbol, Hash>] { category_sym => { tools: [...], summary: '...' } }
      def merged_categories(tools: Legion::MCP::Server.tool_registry, **)
        result = CATEGORIES.transform_values do |config|
          { tools: config[:tools].dup, summary: config[:summary] }
        end

        tools.each do |klass|
          next unless klass.respond_to?(:mcp_category) && klass.mcp_category

          cat = klass.mcp_category.to_sym
          if result.key?(cat)
            result[cat][:tools] |= [klass.tool_name]
          else
            result[cat] = { tools: [klass.tool_name], summary: cat.to_s.tr('_', ' ').capitalize }
          end
        end

        result
      end

      # Keyword-match intent against tool names and descriptions.
      # @param intent_string [String] natural language intent
      # @return [Class, nil] best matching tool CLASS from Server.tool_registry or nil
      def match_tool(intent_string)
        scored = scored_tools(intent_string)
        return nil if scored.empty?

        best = scored.max_by { |entry| entry[:score] }
        return nil if best[:score].zero?

        matched = Server.tool_registry.find { |klass| klass.tool_name == best[:name] }
        log.debug("[mcp][context_compiler] action=match_tool matched=#{matched&.tool_name} " \
                  "score=#{best[:score].round(4)}")
        matched
      end

      # Returns top N keyword-matched tools ranked by score.
      # @param intent_string [String] natural language intent
      # @param limit [Integer] max results (default 5)
      # @return [Array<Hash>] array of { name:, description:, score: }
      def match_tools(intent_string, limit: 5, tools: nil, **)
        index = tools ? build_tool_index(tools: tools) : tool_index
        scored = scored_tools(intent_string, index: index)
                 .select { |entry| entry[:score].positive? }
                 .sort_by { |entry| -entry[:score] }
        scored.first(limit)
      end

      # Returns a hash keyed by tool_name with compressed param info.
      # Memoized — call reset! to clear.
      # @return [Hash<String, Hash>] { name:, description:, params: [String] }
      def tool_index
        tools = Legion::MCP::Server.tool_registry
        cached = @tool_index
        return cached.last if cached && cached.first == tools

        index = build_tool_index(tools: tools)
        @tool_index = [tools, index].freeze
        index
      end

      # Clears the memoized tool_index.
      def reset!
        @tool_index = nil
        Legion::MCP::EmbeddingIndex.reset! if defined?(Legion::MCP::EmbeddingIndex)
      end

      def build_tool_index(tools: Legion::MCP::Server.tool_registry, **)
        tools.each_with_object({}) do |klass, idx|
          raw_schema = klass.input_schema
          schema = raw_schema.is_a?(Hash) ? raw_schema : raw_schema.to_h
          properties = schema[:properties] || {}
          idx[klass.tool_name] = {
            name:        klass.tool_name,
            description: klass.description,
            params:      properties.keys.map(&:to_s)
          }
        end
      end

      def scored_tools(intent_string, index: tool_index, **)
        keywords = intent_string.downcase.split
        return [] if keywords.empty?

        kw_scores = keyword_score_map(keywords, index: index)
        sem_scores = semantic_score_map(intent_string, index: index)
        use_semantic = !sem_scores.empty?

        index.values.map do |entry|
          kw_raw = kw_scores[entry[:name]] || 0
          if use_semantic
            max_kw = kw_scores.values.max || 1
            normalized_kw = max_kw.positive? ? kw_raw.to_f / max_kw : 0.0
            sem = sem_scores[entry[:name]] || 0.0
            blended = (normalized_kw * 0.4) + (sem * 0.6)
          else
            blended = kw_raw.to_f
          end

          { name: entry[:name], description: entry[:description], score: blended }
        end
      end

      def keyword_score_map(keywords, index: tool_index, **)
        index.values.to_h do |entry|
          haystack = "#{entry[:name].downcase} #{entry[:description].downcase}"
          score = keywords.count { |kw| haystack.include?(kw) }
          name_terms = entry[:name].downcase.tr('._-', ' ').split
          score += (keywords & name_terms).length * 3
          [entry[:name], score]
        end
      end

      def semantic_score_map(intent_string, index: tool_index, **)
        return {} unless defined?(Legion::MCP::EmbeddingIndex) && Legion::MCP::EmbeddingIndex.populated?

        matches = Legion::MCP::EmbeddingIndex.semantic_match(intent_string, limit: Legion::MCP::EmbeddingIndex.size)
        matches.each_with_object({}) do |result, scores|
          scores[result[:name]] = result[:score] if index.key?(result[:name])
        end
      end
    end
  end
end
