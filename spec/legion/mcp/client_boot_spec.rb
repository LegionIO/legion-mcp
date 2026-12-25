# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'MCP Client boot' do
  it 'keeps configured remote servers inactive until client boot or explicit registration' do
    client = Legion::MCP::Client
    client.shutdown
    Legion::MCP.reset!
    allow(Legion::Settings).to receive(:dig).and_call_original
    configured = { 'example' => { transport: :http, url: 'https://example.test/mcp' } }
    allow(Legion::Settings).to receive(:dig).with(:mcp, :servers).and_return(configured)
    expect(Legion::MCP::Client::Connection).not_to receive(:new)

    Legion::MCP.server
    expect(Legion::MCP::Client::ServerRegistry.servers).to be_empty
    expect(Legion::MCP::Client::Pool.all_tools).to be_empty

    client.boot
    client.register('another', transport: :http, url: 'https://example.test/another')
    expect(Legion::MCP::Client::ServerRegistry.healthy_servers.keys).to contain_exactly('example', 'another')
  ensure
    Legion::MCP::Client.shutdown
    Legion::MCP.reset!
  end

  it 'loads server registry from settings at boot' do
    Legion::MCP::Client::ServerRegistry.reset!
    settings = {
      'filesystem' => { transport: :stdio, command: 'npx server-filesystem /tmp' },
      'github'     => { transport: :http, url: 'http://localhost:8080/mcp' }
    }
    allow(Legion::Settings).to receive(:dig).with(:mcp, :servers).and_return(settings)

    Legion::MCP::Client.boot
    servers = Legion::MCP::Client::ServerRegistry.servers
    expect(servers).to have_key('filesystem')
    expect(servers).to have_key('github')
  end

  %i[shutdown deregister].each do |operation|
    it "withdraws the registration before #{operation} waits for transport cleanup" do
      client = Legion::MCP::Client
      pool = Legion::MCP::Client::Pool
      client.register(:retiring, transport: :http, url: 'http://example.test/mcp')
      original = pool.connection_for(:retiring)
      closing = Queue.new
      resume = Queue.new
      allow(original).to receive(:disconnect) do
        closing << true
        resume.pop(timeout: 3)
      end

      stopped = Thread.new { operation == :shutdown ? client.shutdown : client.deregister(:retiring) }
      expect(closing.pop(timeout: 2)).to be(true)
      lookup = Thread.new { pool.connection_for(:retiring) }
      expect(lookup.join(1)).to equal(lookup)
      expect(lookup.value).to be_nil
      expect(stopped).to be_alive
      resume << true
      expect(stopped.join(2)).to equal(stopped)
      expect(pool.connection_for(:retiring)).to be_nil
    ensure
      resume&.push(true)
      stopped&.join(3)
      lookup&.join(3)
      Legion::MCP::Client.shutdown
    end
  end

  it 'does nothing when no servers configured' do
    Legion::MCP::Client::ServerRegistry.reset!
    allow(Legion::Settings).to receive(:dig).with(:mcp, :servers).and_return(nil)

    Legion::MCP::Client.boot
    expect(Legion::MCP::Client::ServerRegistry.servers).to be_empty
  end
end
