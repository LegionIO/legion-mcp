# frozen_string_literal: true

require 'mcp'
require 'legion/logging/helper'

module Legion
  module MCP
    # The SDK validates a request and then calls the tool with the original
    # arguments. Apply the same conversion at both boundaries without mutating
    # the caller's data or widening the advertised JSON schema.
    class ToolInputSchema < ::MCP::Tool::InputSchema
      extend Legion::Logging::Helper

      def validate_arguments(arguments)
        super(Legion::MCP::ToolInputSchema.normalize(arguments: arguments, schema: self))
      end

      class << self
        def wrap(schema:, **)
          schema = schema.to_h if schema.instance_of?(::MCP::Tool::InputSchema)
          schema.is_a?(Hash) ? new(schema) : schema
        end

        def normalize(arguments:, schema:, **)
          return arguments unless schema.instance_of?(::MCP::Tool::InputSchema) || schema.instance_of?(self)

          convert(value: arguments, rule: schema.to_h)
        end

        private

        def convert(value:, rule:)
          return value unless rule.is_a?(Hash)

          case value
          when Hash
            return value unless rule[:properties].is_a?(Hash)

            value.to_h { |key, item| [key, convert(value: item, rule: rule[:properties][key.to_sym])] }
          when Array
            return value unless rule[:items].is_a?(Hash)

            value.map { |item| convert(value: item, rule: rule[:items]) }
          when String
            return value unless value.match?(/\A(?:0|-?[1-9][0-9]*)\z/) && integer_field?(rule: rule, value: value)

            Integer(value, 10)
          else
            value
          end
        end

        def integer_field?(rule:, value:)
          branches = rule[:oneOf] || rule[:anyOf] || [rule]
          branches.any? { |branch| branch.is_a?(Hash) && Array(branch[:type]).include?('integer') } &&
            branches.none? { |branch| accepts_string?(rule: branch, value: value) }
        end

        # Unknown branches may accept the string. Leave them to the SDK.
        def accepts_string?(rule:, value:)
          return rule unless rule.is_a?(Hash)
          return false if rule[:type] && !Array(rule[:type]).include?('string')
          return rule[:const] == value if rule.key?(:const)
          return rule[:enum].include?(value) if rule[:enum]

          true
        end
      end
    end
  end
end
