# frozen_string_literal: true

require 'spec_helper'
require 'legion/mcp'

RSpec.describe Legion::MCP do
  before do
    described_class.reset!
    allow(Legion::Settings).to receive(:dig).and_return(nil)
  end

  describe '.server' do
    it 'builds only once if prewarming and a client ask for the server together' do
      entered = Queue.new
      release = Queue.new
      instance = Object.new
      allow(Legion::MCP::Server).to receive(:build) do
        entered << true
        release.pop(timeout: 2)
        instance
      end
      first = Thread.new { described_class.server }
      expect(entered.pop(timeout: 2)).to be(true)
      second = Thread.new { described_class.server }
      expect(second.join(0.05)).to be_nil
      release << true
      expect([first.value, second.value]).to eq([instance, instance])
      expect(Legion::MCP::Server).to have_received(:build).once
    ensure
      2.times { release << true }
      first&.join(3)
      second&.join(3)
    end

    it 'publishes the ready SDK server before warming embeddings' do
      entered = Queue.new
      release = Queue.new
      first_document = true
      embedder = lambda do |_text|
        if first_document
          first_document = false
          entered << described_class.server
          release.pop(timeout: 3)
        end
        [1.0, 0.0]
      end
      allow(Legion::MCP::EmbeddingIndex).to receive(:default_embedder).and_return(embedder)
      allow(Legion::MCP::Server).to receive(:build).and_call_original

      first = Thread.new { described_class.server }
      ready = entered.pop(timeout: 2)
      expect(ready).to be_a(::MCP::Server)
      second = Thread.new { described_class.server }
      expect(second.join(1)).to equal(second)
      expect(second.value).to equal(ready)
      expect(first).to be_alive
      release << true
      expect(first.join(3)).to equal(first)
      expect(first.value).to equal(ready)
      expect(Legion::MCP::Server).to have_received(:build).once
      expect(Legion::MCP::EmbeddingIndex).to be_populated
    ensure
      release&.push(true)
      first&.join(3)
      second&.join(3)
      Legion::MCP::EmbeddingIndex.reset!
    end

    it 'keeps reset independent of an in-flight SDK build and discards its stale publication' do
      entered = Queue.new
      release = Queue.new
      stale = Object.new
      fresh = Object.new
      allow(Legion::MCP::Server).to receive(:build) do
        entered << true
        release.pop(timeout: 3)
        stale
      end
      allow(Legion::MCP::Server).to receive(:populate_embedding_index)

      first = Thread.new { described_class.server }
      expect(entered.pop(timeout: 2)).to be(true)
      reset = Thread.new { described_class.reset! }
      expect(reset.join(1)).to equal(reset)
      release << true
      expect(first.join(2)).to equal(first)
      expect(first.value).to equal(stale)
      expect(Legion::MCP::Server).not_to have_received(:populate_embedding_index)
      allow(Legion::MCP::Server).to receive(:build).and_return(fresh)
      expect(described_class.server).to equal(fresh)
    ensure
      release&.push(true)
      first&.join(3)
      reset&.join(3)
    end

    it 'rejects recursion before publication and allows a subsequent build' do
      allow(Legion::MCP::Server).to receive(:build) { described_class.server }
      expect { described_class.server }.to raise_error(ThreadError, /Recursive MCP server/)
      allow(Legion::MCP::Server).to receive(:build).and_call_original
      expect(described_class.server).to be_a(::MCP::Server)
    end

    it 'allows another construction after a builder raises' do
      allow(Legion::MCP::Server).to receive(:build).and_raise(IOError, 'SDK failed')
      expect { described_class.server }.to raise_error(IOError, 'SDK failed')
      allow(Legion::MCP::Server).to receive(:build).and_call_original
      expect(described_class.server).to be_a(::MCP::Server)
    end

    it 'returns a memoized MCP::Server' do
      s1 = described_class.server
      s2 = described_class.server
      expect(s1).to be(s2)
    end
  end

  describe '.server_for' do
    context 'with auth enabled' do
      before do
        allow(Legion::MCP::Auth).to receive(:auth_enabled?).and_return(true)
        allow(Legion::MCP::Auth).to receive(:require_auth?).and_return(false)
      end

      it 'returns error hash for invalid token' do
        allow(Legion::Settings).to receive(:dig).with(:mcp, :auth, :allowed_api_keys).and_return([])
        result = described_class.server_for(token: 'bad-key')
        expect(result).to eq({ error: 'invalid_api_key' })
      end

      it 'returns error hash for nil token' do
        result = described_class.server_for(token: nil)
        expect(result).to eq({ error: 'missing_token' })
      end

      it 'returns an MCP::Server for valid token' do
        allow(Legion::Settings).to receive(:dig).with(:mcp, :auth, :allowed_api_keys).and_return(['good-key'])
        result = described_class.server_for(token: 'good-key')
        expect(result).to be_a(MCP::Server)
      end
    end

    context 'with auth disabled and require_auth false' do
      before do
        allow(Legion::MCP::Auth).to receive(:auth_enabled?).and_return(false)
        allow(Legion::MCP::Auth).to receive(:require_auth?).and_return(false)
      end

      it 'returns an MCP::Server with default identity when no token given' do
        result = described_class.server_for(token: nil)
        expect(result).to be_a(MCP::Server)
      end

      it 'returns an MCP::Server with default identity even when token is provided' do
        result = described_class.server_for(token: 'any-token')
        expect(result).to be_a(MCP::Server)
      end
    end

    context 'with auth disabled and require_auth true' do
      before do
        allow(Legion::MCP::Auth).to receive(:auth_enabled?).and_return(false)
        allow(Legion::MCP::Auth).to receive(:require_auth?).and_return(true)
      end

      it 'returns default identity when no token is provided' do
        result = described_class.server_for(token: nil)
        expect(result).to be_a(MCP::Server)
      end

      it 'authenticates when a token is provided' do
        allow(Legion::Settings).to receive(:dig).with(:mcp, :auth, :allowed_api_keys).and_return(['good-key'])
        result = described_class.server_for(token: 'good-key')
        expect(result).to be_a(MCP::Server)
      end

      it 'rejects an invalid token when provided' do
        allow(Legion::Settings).to receive(:dig).with(:mcp, :auth, :allowed_api_keys).and_return([])
        result = described_class.server_for(token: 'bad-key')
        expect(result).to eq({ error: 'invalid_api_key' })
      end
    end

    it 'accepts an explicit identity parameter' do
      identity = { user_id: 'explicit', risk_tier: :high }
      result = described_class.server_for(identity: identity)
      expect(result).to be_a(MCP::Server)
    end
  end

  describe '.reset!' do
    it 'clears the memoized server' do
      s1 = described_class.server
      described_class.reset!
      s2 = described_class.server
      expect(s1).not_to be(s2)
    end
  end
end
