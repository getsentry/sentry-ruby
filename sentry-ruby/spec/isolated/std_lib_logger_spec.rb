# frozen_string_literal: true

SimpleCov.command_name "StdLibLogger"

require "tmpdir"

RSpec.describe Sentry::StdLibLogger, order: :defined do
  let(:logger) { ::Logger.new($stdout) }

  context "when logger patch is not enabled" do
    before do
      perform_basic_setup
    end

    it "does not send log using stdlib logger" do
      expect {
        logger.send(:info, "Hello World")
      }.to output(/Hello World/).to_stdout

      expect(sentry_logs).to be_empty
    end
  end

  context "when logger patch is enabled" do
    before do
      perform_basic_setup do |config|
        config.max_log_events = 1
        config.enabled_patches = [:redis, :puma, :http, :logger]
      end
    end

    ["info", "warn", "error", "fatal"].each do |level|
      describe "##{level}" do
        it "send logs using stdlib logger" do
          expect {
            logger.send(level, "Hello World")
          }.to output(/Hello World/).to_stdout

          expect(sentry_logs).to_not be_empty

          log_event = sentry_logs.last

          expect(log_event[:level]).to eql(level)
          expect(log_event[:body]).to eql("Hello World")
          expect(log_event[:attributes]["sentry.origin"][:value]).to eq("auto.log.ruby.std_logger")
        end
      end
    end

    it "keeps SDK diagnostics local while capturing application logs" do
      output = StringIO.new
      sdk_logger = ::Logger.new(output)
      sdk_logger.formatter = ->(severity, _time, progname, message) { "#{severity} #{progname}: #{message}\n" }
      config = Sentry.configuration
      config.sdk_logger = sdk_logger

      Dir.mktmpdir do |directory|
        config.structured_logging.file_path = File.join(directory, "debug.log")
        debug_logger = Sentry::DebugStructuredLogger.new(config)
        debug_logger.clear

        expect(output.string).to eq("DEBUG sentry: DebugStructuredLogger: Cleared events from #{debug_logger.log_file}\n")
        expect(sentry_logs).to be_empty
      end

      logger.info("Application log through Logger")
      Sentry.logger.info("Application log through Sentry")

      expect(sentry_logs.map { |event| event[:body] }).to eq([
        "Application log through Logger",
        "Application log through Sentry"
      ])
    end

    it "keeps writes to the configured SDK logger local" do
      output = StringIO.new
      sdk_logger = ::Logger.new(output, progname: "diagnostics")
      sdk_logger.formatter = ->(severity, _time, progname, message) { "#{severity} #{progname}: #{message}\n" }
      Sentry.configuration.sdk_logger = sdk_logger

      expect(Sentry.configuration.sdk_logger).to equal(sdk_logger)
      expect(Sentry.sdk_logger).to equal(sdk_logger)
      Sentry.configuration.sdk_logger.info("direct diagnostic")
      Sentry.sdk_logger.warn { "lazy diagnostic" }
      Sentry.sdk_logger.add(::Logger::ERROR, "added diagnostic", "custom")
      sdk_logger.debug("custom") { "block diagnostic" }
      Sentry.sdk_logger << "raw diagnostic"

      expect(output.string).to eq("INFO diagnostics: direct diagnostic\nWARN diagnostics: lazy diagnostic\nERROR custom: added diagnostic\nDEBUG custom: block diagnostic\nraw diagnostic")
      expect(sentry_logs).to be_empty

      logger.info("application message")
      expect(sentry_logs.last[:body]).to eq("application message")
    end

    context "when logger level is set to warn" do
      before do
        logger.level = ::Logger::WARN
      end

      it "should not send debug logs to Sentry when logger level is warn" do
        expect {
          logger.debug("Debug message")
        }.to_not output.to_stdout

        expect(sentry_logs).to be_empty
      end

      it "should not send info logs to Sentry when logger level is warn" do
        expect {
          logger.info("Info message")
        }.to_not output.to_stdout

        expect(sentry_logs).to be_empty
      end

      it "should send warn logs to Sentry when logger level is warn" do
        logger.warn("Warn message")

        expect(sentry_logs).to_not be_empty
        log_event = sentry_logs.last
        expect(log_event[:level]).to eql("warn")
        expect(log_event[:body]).to eql("Warn message")
      end

      it "should send error logs to Sentry when logger level is warn" do
        logger.error("Error message")

        expect(sentry_logs).to_not be_empty
        log_event = sentry_logs.last
        expect(log_event[:level]).to eql("error")
        expect(log_event[:body]).to eql("Error message")
      end
    end

    context "when logger level is set to error" do
      before do
        logger.level = ::Logger::ERROR
      end

      it "should not send warn logs to Sentry when logger level is error" do
        logger.warn("Warn message")

        expect(sentry_logs).to be_empty
      end

      it "should send error logs to Sentry when logger level is error" do
        logger.error("Error message")

        expect(sentry_logs).to_not be_empty
        log_event = sentry_logs.last
        expect(log_event[:level]).to eql("error")
        expect(log_event[:body]).to eql("Error message")
      end

      it "should send fatal logs to Sentry when logger level is error" do
        logger.fatal("Fatal message")

        expect(sentry_logs).to_not be_empty
        log_event = sentry_logs.last
        expect(log_event[:level]).to eql("fatal")
        expect(log_event[:body]).to eql("Fatal message")
      end
    end

    context "with std_lib_logger_filter" do
      let(:null_logger) { ::Logger.new(IO::NULL) }

      context "when no filter is configured" do
        it "sends all log messages to Sentry" do
          logger.info("Test message")

          expect(sentry_logs).to_not be_empty
          expect(sentry_logs.last[:body]).to eq("Test message")
        end
      end

      context "when filter always returns true" do
        before do
          Sentry.configuration.std_lib_logger_filter = ->(logger, message, level) { true }
        end

        it "sends log messages to Sentry" do
          logger.info("Test message")

          expect(sentry_logs).to_not be_empty
          expect(sentry_logs.last[:body]).to eq("Test message")
        end
      end

      context "when filter always returns false" do
        before do
          Sentry.configuration.std_lib_logger_filter = ->(logger, message, level) { false }
        end

        it "blocks messages from Sentry but still logs locally" do
          expect {
            logger.info("Test message")
          }.to output(/Test message/).to_stdout

          expect(sentry_logs).to be_empty
        end
      end

      context "when filter uses logger instance for decisions" do
        before do
          Sentry.configuration.std_lib_logger_filter = ->(logger, message, level) do
            !logger.instance_variable_get(:@logdev).nil?
          end
        end

        it "allows logs from regular loggers" do
          logger.info("Regular log message")

          expect(sentry_logs).to_not be_empty
          expect(sentry_logs.last[:body]).to eq("Regular log message")
        end

        it "blocks logs from IO::NULL loggers" do
          null_logger.error("Null log message")

          expect(sentry_logs).to be_empty
        end
      end

      context "when filter uses message content for decisions" do
        before do
          Sentry.configuration.std_lib_logger_filter = ->(logger, message, level) do
            !message.to_s.include?("SKIP")
          end
        end

        it "allows messages without SKIP keyword" do
          logger.info("Regular info message")

          expect(sentry_logs).to_not be_empty
          expect(sentry_logs.last[:body]).to eq("Regular info message")
        end

        it "blocks messages containing SKIP keyword" do
          expect {
            logger.info("SKIP: this should be filtered")
          }.to output(/SKIP: this should be filtered/).to_stdout

          expect(sentry_logs).to be_empty
        end
      end

      context "when filter uses log level for decisions" do
        before do
          Sentry.configuration.std_lib_logger_filter = ->(logger, message, level) do
            [:error, :fatal].include?(level)
          end
        end

        it "allows error and fatal logs" do
          logger.error("Error message")
          logger.fatal("Fatal message")

          expect(sentry_logs.size).to eq(2)
          expect(sentry_logs[0][:body]).to eq("Error message")
          expect(sentry_logs[1][:body]).to eq("Fatal message")
        end

        it "blocks info and warn logs" do
          expect {
            logger.info("Info message")
            logger.warn("Warn message")
          }.to output(/Info message.*Warn message/m).to_stdout

          expect(sentry_logs).to be_empty
        end
      end
    end

    it "does not conflict with the Sentry logger patch" do
      Sentry.configuration.breadcrumbs_logger = [:sentry_logger]
      logger = ::Logger.new(nil)
      logger.info("Hello World")

      expect(sentry_logs).to_not be_empty

      log_event = sentry_logs.last

      expect(log_event[:level]).to eql("info")
      expect(log_event[:body]).to eql("Hello World")

      breadcrumb = Sentry.get_current_scope.breadcrumbs.peek

      expect(breadcrumb.level).to eq("info")
      expect(breadcrumb.message).to eq("Hello World")
    end
  end
end
