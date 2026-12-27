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
