# frozen_string_literal: true

require 'mcp'
require 'legion/logging/helper'

module Legion
  module MCP
    # Classify structured runner output before it becomes protocol text. Only
    # task envelopes carry another outcome. Logs, transcripts, collections of
    # records, exit codes and plain text are data, even when they mention errors.
    module ToolResult
      extend Legion::Logging::Helper

      FAILURE_STATUSES = %w[error failed failure timeout timed_out task.failed task.exception task.expired task.blocked].freeze
      ENVELOPES = %i[result results structuredContent].freeze

      module_function

      # Preserve native SDK content, structure and metadata at every tool boundary.
      def response(result:, error: false, **)
        return result if result.is_a?(::MCP::Tool::Response)

        options = response_options(result: result, error: error)
        if result.is_a?(Hash)
          content = result.fetch(:content) { result['content'] }
          return ::MCP::Tool::Response.new(content, **options) if content.is_a?(Array)
          return ::MCP::Tool::Response.new(**options) if options.key?(:structured_content)
        end
        text = result.is_a?(String) ? result : Legion::JSON.dump(serializable(result: result))
        ::MCP::Tool::Response.new([{ type: 'text', text: text }], **options)
      end

      def response_options(result:, error:, **)
        options = { error: error || failed?(result: result) }
        return options unless result.is_a?(Hash)

        { structuredContent: :structured_content, _meta: :meta }.each do |key, option|
          options[option] = result.fetch(key) { result[key.to_s] } if result.key?(key) || result.key?(key.to_s)
        end
        options
      end
      private_class_method :response_options

      # Preserve the historical Connection hash consumed by LLM dispatch and audit.
      def remote_result(result:, **)
        payload = { content: [], error: Legion::MCP::ToolResult.failed?(result: result) }
        if result.is_a?(Hash)
          payload[:content] = result.fetch(:content) { result.fetch('content', []) }
          %i[structuredContent _meta].each do |key|
            payload[key] = result.fetch(key) { result[key.to_s] } if result.key?(key) || result.key?(key.to_s)
          end
        end
        payload
      end

      def serializable(result:, **)
        return result.to_h if result.is_a?(::MCP::Tool::Response)
        return result.map { |entry| serializable(result: entry) } if result.is_a?(Array)

        result
      end
      private_class_method :serializable

      def failed?(result:, **)
        return result.error? if result.is_a?(::MCP::Tool::Response)
        return false unless result.is_a?(Hash)

        # Traverse only explicit hash wrappers. A batch can successfully
        # report individual failures. Never scan returned rows or content.
        pending = [result]
        seen = {}.compare_by_identity
        until pending.empty?
          payload = pending.pop
          next if seen.key?(payload)

          seen[payload] = true
          return true if failure_marker?(payload)

          ENVELOPES.each do |key|
            nested = payload.fetch(key) { payload[key.to_s] }
            pending << nested if nested.is_a?(Hash)
          end
        end
        false
      end

      def failure_marker?(payload)
        return true if payload.fetch(:success) { payload['success'] } == false
        return true if payload.fetch(:isError) { payload['isError'] } == true

        error = payload.fetch(:error) { payload['error'] }
        return true if error && error != ''

        status = payload.fetch(:status) { payload['status'] }
        FAILURE_STATUSES.include?(status.to_s)
      end
      private_class_method :failure_marker?
    end
  end
end
