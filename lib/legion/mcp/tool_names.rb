# frozen_string_literal: true

require 'digest/sha2'
require 'legion/logging/helper'

module Legion
  module MCP
    module ToolNames
      extend Legion::Logging::Helper

      LIMIT = 64
      INVALID = /[^a-zA-Z0-9_-]/

      module_function

      # Allocate before policy filtering. An identity must never change which
      # registration owns a name. Literal short names precede normalized names
      # and generated aliases, independent of registration order.
      def assign(entries:, **)
        names = entries.map { |entry| entry.fetch(:name).to_s }.uniq
        reserved = {}
        names.sort_by! { |name| [name.length > LIMIT ? 1 : 0, name.match?(INVALID) ? 1 : 0, name] }
        names.to_h do |name|
          adapted = sanitize(name: name, reserved: reserved)
          reserved[adapted] = true
          [name, adapted]
        end
      end

      # A build publishes the native tools to Settings for model clients.
      # Reserve those names even on the first SDK build, then skip only the
      # exact rows published by this server. Keep explicit aliases intact.
      def each_sdk_entry(entries:, builtins:, **)
        names = assign(entries: entries + builtins.map { |tool| { name: tool.tool_name } })
        entries.each do |entry|
          tool = entry[:tool_class]
          next if entry[:source] == :mcp_builtin && entry[:extension] == 'legion-mcp' && entry[:dispatch_type] == :class_call &&
                  builtins.include?(tool) && entry[:name] == tool.tool_name

          yield entry, names.fetch(entry.fetch(:name).to_s)
        end
      end

      def previous_name(name:, **)
        name.to_s.gsub(INVALID, '_').slice(0, LIMIT)
      end

      def sanitize(name:, reserved: {}, **)
        raw = name.to_s
        safe = raw.gsub(INVALID, '_')
        return safe if safe.length <= LIMIT && !reserved.include?(safe)

        digest = Digest::SHA256.hexdigest(raw)[0, 16]
        # N occupied names cannot cover N + 1 distinct candidates.
        (0..reserved.size).each do |index|
          suffix = index.zero? ? "_#{digest}" : "_#{digest}_#{index}"
          candidate = safe[0, LIMIT - suffix.length] + suffix
          return candidate unless reserved.include?(candidate)
        end
        raise ArgumentError, 'No available MCP tool name'
      end
    end
  end
end
