# frozen_string_literal: true

begin
  require "simplecov"
  SimpleCov.command_name "RailsLoggerPatch"
rescue LoadError
end

RSpec.describe "Rails.logger with :logger patch" do
  context "when :logger patch is enabled" do
    before do
      make_basic_app do |config, app|
        config.enabled_patches = [:logger]
        config.max_log_events = 10
        config.sdk_logger = Logger.new(nil)

        app.config.log_level = log_level
      end

      Rails.logger = Logger.new(nil)
      Rails.logger.level = log_level
    end

    context "when Rails logger level is configured to debug" do
      let(:log_level) { ::Logger::DEBUG }

      it "captures Rails.logger calls when :logger patch is enabled" do
        Rails.logger.debug("Test debug message")
        Rails.logger.info("Test info message")
        Rails.logger.warn("Test warning message")
        Rails.logger.error("Test error message")
        Rails.logger.fatal("Test fatal message")

        Sentry.get_current_client.log_event_buffer.flush

        expect(sentry_logs).not_to be_empty

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).to include(
          "Test debug message",
          "Test info message",
          "Test warning message",
          "Test error message",
          "Test fatal message"
        )

        test_logs = sentry_logs.select { |log| log[:body].start_with?("Test ") }
        log_levels = test_logs.map { |log| log[:level] }
        expect(log_levels).to contain_exactly("debug", "info", "warn", "error", "fatal")
      end

      it "captures Rails.logger calls with block syntax" do
        Rails.logger.info { "Block message" }

        Sentry.get_current_client.log_event_buffer.flush

        expect(sentry_logs).not_to be_empty

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).to include("Block message")

        block_log = sentry_logs.find { |log| log[:body] == "Block message" }
        expect(block_log[:level]).to eq("info")
      end

      it "captures Rails.logger calls with progname" do
        Rails.logger.info("MyProgram") { "Message with progname" }

        Sentry.get_current_client.log_event_buffer.flush

        expect(sentry_logs).not_to be_empty

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).to include("Message with progname")

        progname_log = sentry_logs.find { |log| log[:body] == "Message with progname" }
        expect(progname_log[:level]).to eq("info")
      end

      it "does not capture Sentry SDK internal logs" do
        Rails.logger.info(Sentry::Logger::PROGNAME) { "Internal Sentry message" }

        Sentry.get_current_client.log_event_buffer.flush

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).not_to include("Internal Sentry message")
      end

      it "keeps public SDK logger writes local when the SDK uses a Rails logger" do
        output = StringIO.new
        sink = ActiveSupport::Logger.new(output)
        sdk_logger = if defined?(ActiveSupport::BroadcastLogger)
                       ActiveSupport::BroadcastLogger.new(sink)
        else
          sink
        end
        Sentry.configuration.sdk_logger = sdk_logger

        Sentry.sdk_logger.info("SDK diagnostic")
        Rails.logger.info("Application message")
        Sentry.get_current_client.log_event_buffer.flush

        expect(output.string).to include("SDK diagnostic")
        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).to include("Application message")
        expect(log_messages).not_to include("SDK diagnostic")
      end

      it "strips whitespace from log messages" do
        Rails.logger.info("  Message with whitespace  ")

        Sentry.get_current_client.log_event_buffer.flush

        expect(sentry_logs).not_to be_empty

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).to include("Message with whitespace")
      end

      it "handles non-string log messages" do
        Rails.logger.info(12345)

        Sentry.get_current_client.log_event_buffer.flush

        expect(sentry_logs).not_to be_empty

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).to include("12345")
      end
    end

    context "when Rails logger level is configured to warn" do
      let(:log_level) { ::Logger::WARN }

      it "does not send debug logs to Sentry when Rails logger level is warn" do
        expect {
          Rails.logger.debug("Debug message should not be sent")
        }.not_to output.to_stdout

        Sentry.get_current_client.log_event_buffer.flush

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).not_to include("Debug message should not be sent")
      end

      it "does not send info logs to Sentry when Rails logger level is warn" do
        expect {
          Rails.logger.info("Info message should not be sent")
        }.not_to output.to_stdout

        Sentry.get_current_client.log_event_buffer.flush

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).not_to include("Info message should not be sent")
      end

      it "sends warn logs to Sentry when Rails logger level is warn" do
        Rails.logger.warn("Warn message should be sent")

        Sentry.get_current_client.log_event_buffer.flush

        expect(sentry_logs).not_to be_empty

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).to include("Warn message should be sent")

        warn_log = sentry_logs.find { |log| log[:body] == "Warn message should be sent" }
        expect(warn_log[:level]).to eq("warn")
      end

      it "sends error logs to Sentry when Rails logger level is warn" do
        Rails.logger.error("Error message should be sent")

        Sentry.get_current_client.log_event_buffer.flush

        expect(sentry_logs).not_to be_empty

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).to include("Error message should be sent")

        error_log = sentry_logs.find { |log| log[:body] == "Error message should be sent" }
        expect(error_log[:level]).to eq("error")
      end
    end

    context "when Rails logger level is configured to error" do
      let(:log_level) { ::Logger::ERROR }

      it "does not send warn logs to Sentry when Rails logger level is error" do
        expect {
          Rails.logger.warn("Warn message should not be sent")
        }.not_to output.to_stdout

        Sentry.get_current_client.log_event_buffer.flush

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).not_to include("Warn message should not be sent")
      end

      it "sends error logs to Sentry when Rails logger level is error" do
        Rails.logger.error("Error message should be sent")

        Sentry.get_current_client.log_event_buffer.flush

        expect(sentry_logs).not_to be_empty

        log_messages = sentry_logs.map { |log| log[:body] }
        expect(log_messages).to include("Error message should be sent")

        error_log = sentry_logs.find { |log| log[:body] == "Error message should be sent" }
        expect(error_log[:level]).to eq("error")
      end
    end
  end

  it "keeps Active Job diagnostics local when the SDK uses the default Rails logger" do
    previous_logger = Rails.logger
    Rails.logger = nil
    output = StringIO.new
    rails_logger = ::Logger.new(output)
    rails_logger.formatter = proc { |level, _time, progname, message| "#{level} #{progname}: #{message}\n" }

    Sentry::Rails::Test::Application.define do |app|
      app.config.logger = rails_logger
      app.initializer :configure_sentry do
        Sentry.init do |config|
          config.dsn = "http://12345:67890@sentry.localdomain:3000/sentry/42"
          config.transport.transport_class = Sentry::DummyTransport
          config.enabled_patches = [:logger]
          config.background_worker_threads = 0
          config.max_log_events = 1
        end
      end
    end
    Sentry.sdk_logger.info("Direct SDK diagnostic")
    job = ActiveJob::Base.new
    job.define_singleton_method(:_sentry=) { |_payload| raise "Cannot assign job context" }
    payload = job.serialize
    Sentry.get_current_client.log_event_buffer.flush
    Sentry::TestHelper.clear_sentry_events

    job.deserialize(payload)

    expect(output.string).to include(
      "ERROR sentry: sentry-rails: failed to extract _sentry payload: RuntimeError: Cannot assign job context"
    )
    expect(sentry_logs).to be_empty

    Rails.logger.info("Application log")
    expect(sentry_logs.map { |log| log[:body] }).to eq(["Application log"])
  ensure
    Rails.logger = previous_logger
  end

  context "when Rails.logger is a BroadcastLogger", skip: !defined?(ActiveSupport::BroadcastLogger) do
    let(:string_io1) { StringIO.new }
    let(:string_io2) { StringIO.new }
    let(:logger1) { Logger.new(string_io1) }
    let(:logger2) { Logger.new(string_io2) }
    let(:broadcast_logger) { ActiveSupport::BroadcastLogger.new(logger1, logger2) }
    let(:broadcast_app) do
      make_basic_app do |config|
        config.enabled_patches = [:logger]
        config.max_log_events = 10
        config.sdk_logger = Logger.new(nil)
      end
    end

    before do
      broadcast_app
      Rails.logger = broadcast_logger
    end

    it "captures logs from BroadcastLogger" do
      Rails.logger.info("Broadcast message")

      Sentry.get_current_client.log_event_buffer.flush

      expect(sentry_logs).not_to be_empty

      log_messages = sentry_logs.map { |log| log[:body] }
      expect(log_messages).to include("Broadcast message")

      broadcast_log = sentry_logs.find { |log| log[:body] == "Broadcast message" }
      expect(broadcast_log[:level]).to eq("info")

      expect(string_io1.string).to include("Broadcast message")
      expect(string_io2.string).to include("Broadcast message")
    end
  end
end
