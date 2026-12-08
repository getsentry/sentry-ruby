# frozen_string_literal: true

RSpec.describe Sentry::SDK::Diagnostics do
  let(:string_io) { StringIO.new }
  let(:logger) { Logger.new(string_io) }

  let(:helper_class) do
    Class.new do
      include Sentry::SDK::Diagnostics
      attr_accessor :sdk_logger

      def initialize(sdk_logger)
        @sdk_logger = sdk_logger
      end
    end
  end

  let(:logger_helper) { helper_class.new(logger) }

  describe ".log" do
    it "does not evaluate the message when the logger is missing or filters the level" do
      logger.level = Logger::INFO

      expect {
        described_class.log(:debug, logger: nil) { raise "message evaluated" }
        described_class.log(:debug, logger: logger) { raise "message evaluated" }
      }.not_to output.to_stderr
    end

    it "reports formatter failures to stderr with the original diagnostic" do
      logger.formatter = ->(*) { raise IOError, "formatter failed" }

      expect {
        described_class.log(:warn, logger: logger) { "Diagnostic message" }
      }.to output(/Sentry SDK logging failed \(IOError: formatter failed\): Diagnostic message/).to_stderr
    end
  end

  describe "#log_error" do
    it "logs exception message with description" do
      exception = StandardError.new("Something went wrong")
      logger_helper.log_error("test_error", exception)

      expect(string_io.string).to include("test_error: Something went wrong")
    end

    it "includes backtrace when debug is true" do
      exception = StandardError.new("Error")
      exception.set_backtrace(["it_broke.rb:1"])

      logger_helper.log_error("test_error", exception, debug: true)

      expect(string_io.string).to include("it_broke.rb:1")
    end
  end

  describe "stderr fallback when logger fails" do
    shared_examples "falls back to stderr" do |method_name, *args|
      it "outputs to stderr with error class and message" do
        broken_logger = Class.new do
          def debug(*); raise IOError, "oops"; end
          def warn(*); raise IOError, "oops"; end
        end.new

        helper = helper_class.new(broken_logger)

        expect($stderr).to receive(:puts).with(/Sentry SDK logging failed \(IOError:/)
        expect { helper.public_send(method_name, *args) }.not_to raise_error
      end
    end

    context "#log_debug" do
      include_examples "falls back to stderr", :log_debug, "Debug message"
    end

    context "#log_warn" do
      include_examples "falls back to stderr", :log_warn, "Warning message"
    end

    it "includes backtrace in stderr output" do
      broken_logger = Class.new do
        def error(*)
          error = IOError.new("oops")
          error.set_backtrace([
            "logger.rb:42:in `write'",
            "logger.rb:10:in `error'"
          ])

          raise error
        end
      end.new

      helper = helper_class.new(broken_logger)

      stderr_output = nil
      expect($stderr).to receive(:puts) { |msg| stderr_output = msg }

      helper.log_error("Test message", StandardError.new("Error"))

      expect(stderr_output).to include("IOError: oops")
      expect(stderr_output).to include("logger.rb:42:in `write'")
      expect(stderr_output).to include("logger.rb:10:in `error'")
    end
  end

  describe "custom JSON logger with encoding errors" do
    # Custom logger from GitHub issue #2805
    let(:json_logger) do
      Class.new(::Logger) do
        class JsonFormatter
          def call(level, _, _, m)
            { severity: level, message: m }.to_json << "\n"
          end
        end

        def initialize(*)
          super
          self.formatter = JsonFormatter.new
        end
      end.new(StringIO.new)
    end

    let(:logger_helper) { helper_class.new(json_logger) }

    it "scrubs invalid UTF-8 in stderr output when JSON logger fails on encoding" do
      helper = helper_class.new(json_logger)

      invalid_message = "a\x92b"
      exception = StandardError.new("oops")

      stderr_message = nil
      expect($stderr).to receive(:puts) { |msg| stderr_message = msg }

      expect { helper.log_error(invalid_message, exception) }.not_to raise_error

      expect(stderr_message).to include("JSON::GeneratorError")
      expect(stderr_message).to include("a<?>b")
      expect(stderr_message).to include("oops")
    end
  end
end
