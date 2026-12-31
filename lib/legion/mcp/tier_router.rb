# frozen_string_literal: true

require 'digest'
require 'legion/mcp/patterns/store'
require 'legion/mcp/context_guard'
require 'legion/mcp/utils'
require 'legion/mcp/tool_result'

module Legion
  module MCP
    module TierRouter
      CONFIDENCE_TIER0 = 0.8
      CONFIDENCE_TIER1 = 0.6

      extend Legion::Logging::Helper

      module_function

      def route(intent:, params: {}, context: {}) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
        start_time = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        normalized = normalize_intent(intent)
        intent_hash = Digest::SHA256.hexdigest(normalized)
        request_id = Legion::MCP::Utils.request_id_from(context, params) || "route_#{intent_hash[0, 8]}"

        log.info("[mcp] tier_router.start #{Legion::MCP::Utils.format_fields(
          request_id: request_id, intent_hash: intent_hash[0, 12],
          intent: Legion::MCP::Utils.summarize_text(intent),
          params: Legion::MCP::Utils.summarize_params(params),
          context_keys: context.respond_to?(:keys) ? context.keys.map(&:to_s) : []
        )}")

        Legion::MCP::ContextGuard.record_request(intent_hash)

        pattern = Legion::MCP::Patterns::Store.lookup(intent_hash, request_id: request_id)
        lookup_source = :exact

        unless pattern
          pattern = try_semantic_lookup(normalized, request_id: request_id)
          lookup_source = pattern ? :semantic : :miss
        end

        log.info("[mcp] tier_router.lookup #{Legion::MCP::Utils.format_fields(
          request_id: request_id, source: lookup_source,
          confidence: pattern&.dig(:confidence)&.round(3),
          tool_chain: Array(pattern&.dig(:tool_chain))
        )}")

        unless pattern
          log.info("[mcp] tier_router.decision #{Legion::MCP::Utils.format_fields(
            request_id: request_id, tier: 2, reason: 'no matching pattern'
          )}")
          return tier2_response('no matching pattern')
        end

        # After semantic lookup, track against the matched pattern's hash, not the incoming intent hash
        matched_hash = pattern[:intent_hash] || intent_hash
        confidence = pattern[:confidence] || 0.0

        if confidence < CONFIDENCE_TIER1
          log.info("[mcp] tier_router.decision #{Legion::MCP::Utils.format_fields(
            request_id: request_id, tier: 2, reason: 'low confidence',
            confidence: confidence.round(3), tool_chain: Array(pattern[:tool_chain])
          )}")
          return tier2_response('low confidence')
        end

        if confidence < CONFIDENCE_TIER0
          log.info("[mcp] tier_router.decision #{Legion::MCP::Utils.format_fields(
            request_id: request_id, tier: 1,
            reason: 'confidence below tier 0 threshold',
            confidence: confidence.round(3), tool_chain: Array(pattern[:tool_chain])
          )}")
          return tier1_response(pattern, 'confidence below tier 0 threshold')
        end

        guard_result = Legion::MCP::ContextGuard.check(pattern, params, context)
        log.info("[mcp] tier_router.guard #{Legion::MCP::Utils.format_fields(
          request_id: request_id, passed: guard_result[:passed], reason: guard_result[:reason]
        )}")
        unless guard_result[:passed]
          log.info("[mcp] tier_router.decision #{Legion::MCP::Utils.format_fields(
            request_id: request_id, tier: 1, reason: guard_result[:reason], confidence: confidence.round(3)
          )}")
          return tier1_response(pattern, guard_result[:reason])
        end

        begin
          log.info("[mcp] tier_router.execute #{Legion::MCP::Utils.format_fields(
            request_id: request_id, tool_chain: Array(pattern[:tool_chain]),
            params: Legion::MCP::Utils.summarize_params(params)
          )}")

          results = execute_tool_chain(pattern[:tool_chain], params, request_id: request_id)
          failed = results.any? { |result| Legion::MCP::ToolResult.failed?(result: result) }
          if failed
            response = results.size == 1 ? results.first : results
            Legion::MCP::Patterns::Store.record_miss(matched_hash, request_id: request_id)
          else
            response = generate_response(results, pattern)
            Legion::MCP::Patterns::Store.record_hit(matched_hash, request_id: request_id)
            Legion::MCP::Patterns::Store.learn_response_template(matched_hash, results.first, request_id: request_id) if results.size == 1
          end

          elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - start_time) * 1000).round(2)
          log.info("[mcp] tier_router.complete #{Legion::MCP::Utils.format_fields(
            request_id: request_id, tier: 0, latency_ms: elapsed_ms,
            confidence: pattern[:confidence]&.round(3),
            response: Legion::MCP::Utils.summarize_result(response)
          )}")
          {
            tier:               0,
            success:            !failed,
            response:           response,
            latency_ms:         elapsed_ms,
            pattern_confidence: pattern[:confidence]
          }
        rescue NameError, TypeError, ArgumentError, FrozenError
          raise
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'legion.mcp.tier_router.route')
          log.warn("[mcp] tier_router.execute.failed #{Legion::MCP::Utils.format_fields(
            request_id: request_id, error: e.message, tool_chain: Array(pattern[:tool_chain])
          )}")
          Legion::MCP::Patterns::Store.record_miss(matched_hash, request_id: request_id)
          tier1_response(pattern, "tool chain failed: #{e.message}")
        end
      end

      def normalize_intent(intent)
        Legion::MCP::Utils.normalize_intent(text: intent)
      end

      def execute_tool_chain(tool_chain, params, request_id: nil)
        steps = tool_chain.map do |name|
          tool = find_tool_class(name)
          raise KeyError, "unknown tool: #{name}" unless tool

          [name, tool]
        end
        results = []
        steps.each do |tool_name, tool_class|
          log.info("[mcp] tier_router.tool_call.start #{Legion::MCP::Utils.format_fields(
            request_id: request_id, tool_name: tool_name, params: Legion::MCP::Utils.summarize_params(params)
          )}")

          result = if params.empty?
                     tool_class.call
                   else
                     tool_class.call(**params.transform_keys(&:to_sym))
                   end

          log.info("[mcp] tier_router.tool_call.complete #{Legion::MCP::Utils.format_fields(
            request_id: request_id, tool_name: tool_name, result: Legion::MCP::Utils.summarize_result(result)
          )}")

          results << result
          break if Legion::MCP::ToolResult.failed?(result: result)
        rescue NameError, TypeError, ArgumentError, FrozenError
          raise
        rescue StandardError => e
          handle_exception(e, level: :warn, operation: 'legion.mcp.tier_router.execute_tool_chain')
          results << { error: e.message }
          break
        end
        results
      end

      def generate_response(results, pattern)
        template = pattern[:response_template]

        if template && transformer_available?
          begin
            client = Legion::Extensions::Transformer::Client.new
            rendered = client.transform(transformation: template, payload: { results: results })
            return rendered[:result] if rendered[:success]
          rescue NameError, TypeError, ArgumentError, FrozenError
            raise
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'legion.mcp.tier_router.generate_response')
          end
        end

        results.size == 1 ? results.first : results
      end

      def try_semantic_lookup(normalized_intent, request_id: nil)
        intent_vector = Legion::MCP::EmbeddingIndex.embed(text: normalized_intent, task: :query)
        return nil unless intent_vector

        Legion::MCP::Patterns::Store.lookup_semantic(intent_vector, request_id: request_id)
      rescue NameError, TypeError, ArgumentError, FrozenError
        raise
      rescue StandardError => e
        handle_exception(e, level: :warn, operation: 'legion.mcp.tier_router.try_semantic_lookup')
        log.debug("[mcp] tier_router.semantic_lookup.failed #{Legion::MCP::Utils.format_fields(
          request_id: request_id, error: e.message
        )}")
        nil
      end

      def find_tool_class(tool_name)
        Legion::MCP::Server.tool_registry.find do |klass|
          klass.respond_to?(:tool_name) && klass.tool_name == tool_name
        end
      end

      def transformer_available?
        defined?(Legion::Extensions::Transformer::Client)
      end

      def tier1_response(pattern, reason)
        { tier: 1, response: nil, pattern: pattern, reason: reason }
      end

      def tier2_response(reason)
        { tier: 2, response: nil, reason: reason }
      end
    end
  end
end
