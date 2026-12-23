# frozen_string_literal: true

RSpec.describe Sentry::SpotlightTransport do
  let(:configuration) do
    Sentry::Configuration.new.tap do |config|
      config.spotlight = true
      config.sdk_logger = Logger.new(nil)
    end
  end

  let(:custom_configuration) do
    Sentry::Configuration.new.tap do |config|
      config.spotlight = 'http://foobar@test.com'
      config.sdk_logger = Logger.new(nil)
    end
  end

  let(:client) { Sentry::Client.new(configuration) }
  let(:event) { client.event_from_message("foobarbaz") }
  let(:data) do
    subject.serialize_envelope(subject.envelope_from_event(event)).first
  end

  subject { described_class.new(configuration) }

  it 'logs a debug message during initialization' do
    string_io = StringIO.new
    configuration.sdk_logger = Logger.new(string_io)

    subject

    expect(string_io.string).to include('sentry: [Spotlight] initialized for url http://localhost:8969/stream')
  end

  describe '#endpoint' do
    it 'returs correct endpoint' do
      expect(subject.endpoint).to eq('/stream')
    end

    it 'keeps the path of a custom URL' do
      configuration.spotlight = 'http://localhost:8969/stream/session-id'

      expect(subject.endpoint).to eq('/stream/session-id')
    end

    it 'falls back to /stream when a custom URL has no path' do
      ['http://localhost:8969', 'http://localhost:8969/'].each do |url|
        configuration.spotlight = url

        expect(described_class.new(configuration).endpoint).to eq('/stream')
      end
    end
  end

  describe '#conn' do
    it 'returns connection with default host' do
      expect(subject.conn).to be_a(Net::HTTP)
      expect(subject.conn.address).to eq('localhost')
      expect(subject.conn.port).to eq(8969)
      expect(subject.conn.use_ssl?).to eq(false)
    end

    it 'returns connection with overriden host' do
      subject = described_class.new(custom_configuration)
      expect(subject.conn).to be_a(Net::HTTP)
      expect(subject.conn.address).to eq('test.com')
      expect(subject.conn.port).to eq(80)
      expect(subject.conn.use_ssl?).to eq(false)
    end

    it 'returns an SSL connection with the default HTTPS port' do
      configuration.spotlight = 'https://foobar@test.com'
      connection = described_class.new(configuration).conn

      expect(connection.address).to eq('test.com')
      expect(connection.port).to eq(443)
      expect(connection.use_ssl?).to eq(true)
    end

    it 'preserves an explicitly specified HTTPS port' do
      configuration.spotlight = 'https://foobar@test.com:8443'
      connection = described_class.new(configuration).conn

      expect(connection.address).to eq('test.com')
      expect(connection.port).to eq(8443)
      expect(connection.use_ssl?).to eq(true)
    end
  end

  describe '#send_data' do
    it 'posts to the path of a custom URL' do
      configuration.spotlight = 'http://localhost:8969/stream/session-id'
      request = stub_request(:post, 'http://localhost:8969/stream/session-id').to_return(status: 200)

      subject.send_data(data)

      expect(request).to have_been_requested
    end

    it 'logs one warning, pauses after a failure, and recovers' do
      string_io = StringIO.new
      configuration.sdk_logger = Logger.new(string_io, level: :warn)
      request = stub_request(:post, 'http://localhost:8969/stream').to_raise(Errno::ECONNREFUSED)

      2.times { subject.send_data(data) }
      expect(request).to have_been_requested.once

      Timecop.travel(Time.now + described_class::RETRY_DELAY) { subject.send_data(data) }
      expect(request).to have_been_requested.twice
      expect(string_io.string.scan('[Spotlight] Failed to send').size).to eq(1)

      request.to_return(status: 200)
      Timecop.travel(Time.now + 2 * described_class::RETRY_DELAY) { 2.times { subject.send_data(data) } }
      expect(request).to have_been_requested.times(4)
    end
  end
end
