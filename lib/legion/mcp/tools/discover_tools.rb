# frozen_string_literal: true

module Legion
  module MCP
    module Tools
      class DiscoverTools < ::MCP::Tool
        tool_name 'legion.tools'
        description 'Discover available Legion tools by category or intent. Returns compressed definitions to reduce context. ' \
                    'Use tool_names with schema: true to load full schemas for deferred tools.'

        input_schema(
          properties: {
            category:   {
              type:        'string',
              description: 'Tool category: tasks, chains, relationships, extensions, schedules, workers, rbac, status, describe'
            },
            intent:     {
              type:        'string',
              description: 'Describe what you want to do and relevant tools will be ranked'
            },
            tool_names: {
              type:        'array',
              items:       { type: 'string' },
              description: 'Specific tool names to retrieve full schemas for (e.g., ["legion.ask_peer", "legion.list_peers"])'
            },
            schema:     {
              type:        'boolean',
              description: 'When true with tool_names, returns full JSON schemas for the specified tools'
            }
          }
        )

        class << self
          include Legion::Logging::Helper

          # Preserve the public SDK descriptor. Only this server's class
          # receives the same live selection used by its tools/list handler.
          def for_session(**, &available)
            Class.new(self) do
              tool_name Legion::MCP::Tools::DiscoverTools.tool_name
              description Legion::MCP::Tools::DiscoverTools.description
              input_schema Legion::MCP::Tools::DiscoverTools.input_schema
              @available = available
            end
          end

          def call(category: nil, intent: nil, tool_names: nil, schema: nil, server_context: nil)
            log.info('Starting legion.mcp.tools.discover_tools.call')
            identity = server_context&.[](:identity)
            tools = @available&.call
            tools ||= Legion::MCP::ToolGovernance.filter_tools(Legion::MCP::Server.tool_registry, identity) if identity
            selection = tools ? { tools: tools } : {}
            if tool_names && schema
              resolve_schemas(tool_names, identity: identity, **selection)
            elsif category
              lookup_category(category, **selection)
            elsif intent
              results = Legion::MCP::ContextCompiler.match_tools(intent, limit: 5, **selection)
              text_response({ matched_tools: results })
            else
              text_response(Legion::MCP::ContextCompiler.compressed_catalog(**selection))
            end
          rescue NameError, TypeError, ArgumentError, FrozenError
            raise
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'legion.mcp.tools.discover_tools.call')
            error_response("Failed: #{e.message}")
          end

          private

          def resolve_schemas(tool_names, identity:, tools: nil, **)
            tools ||= Legion::MCP::ToolGovernance.filter_tools(Legion::MCP::Server.tool_registry, identity)
            schemas = Legion::MCP::DeferredRegistry.resolve_schemas(tool_names, tools)
            if schemas.empty?
              error_response("No tools found matching: #{tool_names.join(', ')}")
            else
              text_response({ schemas: schemas })
            end
          end

          def lookup_category(category, **selection)
            result = Legion::MCP::ContextCompiler.category_tools(category.to_sym, **selection)
            return error_response("Unknown category: #{category}") if result.nil?

            text_response(result)
          end

          def text_response(data)
            ::MCP::Tool::Response.new([{ type: 'text', text: Legion::JSON.dump(data) }])
          end

          def error_response(msg)
            ::MCP::Tool::Response.new([{ type: 'text', text: Legion::JSON.dump({ error: msg }) }], error: true)
          end
        end
      end
    end
  end
end
