# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe Legion::MCP::Client::Pool do
  let(:registry) { Legion::MCP::Client::ServerRegistry }
  let(:catalog) { Legion::Settings::Extensions }
  let(:tool) { { name: 'pool_sample', description: 'Example tool', input_schema: { type: 'object' } } }
  let(:entered) { Queue.new }
  let(:release) { Queue.new }

  before do
    described_class.reset!
    registry.reset!
  end

  after do
    described_class.reset!
    registry.reset!
    catalog.unregister_tool(tool[:name])
  end

  def register(name:)
    registry.register(name, transport: :http, url: 'https://example.test/mcp')
    connection = described_class.connection_for(name)
    allow(connection).to receive(:current_catalog?).and_return(true)
    connection
  end

  def pause_remote
    entered << true
    release.pop
  end

  # The foreground read must finish while the remote operation is still paused.
  def during(operation:)
    worker = Thread.new { described_class.public_send(operation) }
    expect(entered.pop(timeout: 5)).to be(true)
    Timeout.timeout(5) { yield }
    release << true
    worker.value
  ensure
    release << true if worker&.alive?
    worker&.join(5)
  end

  describe '.connection_for' do
    it 'creates and caches connections' do
      connection = register(name: 'test')
      expect(connection).to be_a(Legion::MCP::Client::Connection)
      expect(described_class.connection_for('test')).to equal(connection)
    end

    it 'returns nil for unknown servers' do
      expect(described_class.connection_for('nonexistent')).to be_nil
    end

    it 'does not return a cached connection after registration is removed' do
      register(name: 'test')
      registry.deregister('test')

      expect(described_class.connection_for('test')).to be_nil
    end
  end

  describe '.all_tools' do
    it 'registers tools from healthy servers and isolates a failed connection' do
      failed = register(name: 'failed')
      healthy = register(name: 'healthy')
      allow(failed).to receive(:tools).and_raise(Legion::MCP::Client::ConnectionError, 'offline')
      allow(healthy).to receive(:tools).and_return([tool])
      allow(described_class).to receive(:handle_exception)

      tools = described_class.all_tools

      expect(tools.size).to eq(1)
      expect(tools.first).to include(tool.merge(mcp_server: 'healthy', dispatch_type: :mcp_remote))
      expect(catalog.find_tool(tool[:name])).to include(extension: 'mcp:healthy', input_schema: tool[:input_schema])
      expect(registry.healthy_servers.keys).to eq(['healthy'])
      expect(described_class).to have_received(:handle_exception).with(
        an_instance_of(Legion::MCP::Client::ConnectionError), level: :warn,
        operation: 'legion.mcp.client.pool.all_tools', server: 'failed'
      )
    end

    it 'propagates programming errors without marking a server unhealthy' do
      connection = register(name: 'test')
      allow(connection).to receive(:tools).and_raise(NoMethodError, 'contract changed')

      expect { described_class.all_tools }.to raise_error(NoMethodError, /contract changed/)
      expect(registry.healthy_servers).to have_key('test')
    end

    it 'does not mark a replacement server unhealthy when an old request fails' do
      connection = register(name: 'test')
      allow(described_class).to receive(:handle_exception)
      allow(connection).to receive(:tools) do
        pause_remote
        raise IOError, 'retired'
      end

      results = during(operation: :all_tools) do
        described_class.reset!
        expect(register(name: 'test')).not_to equal(connection)
      end

      expect(results).to eq([])
      expect(registry.healthy_servers).to have_key('test')
    end
  end

  describe '.refresh_tools!' do
    it 'does not hold up ordinary discovery while refreshing the same connection' do
      connection = register(name: 'test')
      allow(connection).to receive(:tools) do |force_refresh:|
        pause_remote if force_refresh
        [tool.merge(description: force_refresh ? 'new' : 'cached')]
      end

      refreshed = during(operation: :refresh_tools!) do
        expect(described_class.all_tools.first[:description]).to eq('cached')
      end

      expect(refreshed.first[:description]).to eq('new')
      expect(catalog.find_tool(tool[:name])[:description]).to eq('new')
      expect(connection).to have_received(:tools).twice
    end

    it 'reports a failed refresh once and leaves a connected server available for cached reads' do
      connection = register(name: 'test')
      allow(connection).to receive(:connected?).and_return(true)
      allow(connection).to receive(:tools).with(force_refresh: true).and_raise(IOError, 'offline')
      allow(connection).to receive(:tools).with(force_refresh: false).and_return([tool])
      allow(described_class).to receive(:handle_exception)

      expect(described_class.refresh_tools!).to eq([])
      expect(described_class).to have_received(:handle_exception).with(
        an_instance_of(IOError), level: :warn, operation: 'legion.mcp.client.pool.refresh_tools!', server: 'test'
      ).once
      expect(described_class.all_tools.first).to include(name: tool[:name])
    end

    it 'discards a response completed after reset without publishing it' do
      connection = register(name: 'test')
      allow(connection).to receive(:tools) do
        pause_remote
        [tool]
      end

      refreshed = during(operation: :refresh_tools!) { described_class.reset! }

      expect(refreshed).to eq([])
      expect(catalog.find_tool(tool[:name])).to be_nil
    end
  end

  describe '.reset!' do
    it 'detaches the entire old pool before waiting on disconnect' do
      first = register(name: 'first')
      second = register(name: 'second')
      allow(first).to receive(:disconnect) { pause_remote }
      replacement = nil

      during(operation: :reset!) do
        replacement = described_class.connection_for('second')
        expect(replacement).not_to equal(second)
      end

      expect(described_class.connection_for('second')).to equal(replacement)
    end

    it 'reports an operational close failure and still closes other connections' do
      first = register(name: 'first')
      second = register(name: 'second')
      allow(first).to receive(:disconnect).and_raise(IOError, 'offline')
      allow(second).to receive(:disconnect)
      allow(described_class).to receive(:handle_exception)

      described_class.reset!

      expect(second).to have_received(:disconnect)
      expect(described_class).to have_received(:handle_exception).with(
        an_instance_of(IOError), level: :warn, operation: 'legion.mcp.client.pool.reset!'
      )
    end
  end
end
