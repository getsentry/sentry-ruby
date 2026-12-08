# frozen_string_literal: true

module Sentry
  module SDK
    # @private
    module Diagnostics
      def self.log(level, message = nil, logger: Sentry.configuration&.sdk_logger, fallback_message: nil)
        logger&.public_send(level, LOGGER_PROGNAME) do
          message = yield if block_given?
          message
        end
      rescue StandardError => e
        log_to_stderr(e, message, fallback_message: fallback_message)
      end

      # @!visibility private
      def log_error(message, exception, debug: false)
        message = "#{message}: #{exception.message}"
        message += "\n#{exception.backtrace.join("\n")}" if debug && exception.backtrace

        Diagnostics.log(:error, message, logger: sdk_logger)
      rescue StandardError => e
        log_to_stderr(e, message)
      end

      # @!visibility private
      def log_debug(message)
        Diagnostics.log(:debug, message, logger: sdk_logger)
      rescue StandardError => e
        log_to_stderr(e, message)
      end

      # @!visibility private
      def log_warn(message)
        Diagnostics.log(:warn, message, logger: sdk_logger)
      rescue StandardError => e
        log_to_stderr(e, message)
      end

      # @!visibility private
      def sdk_logger
        @sdk_logger ||= Sentry.sdk_logger
      end

      # @!visibility private
      def log_to_stderr(error, message, fallback_message: nil)
        return $stderr.puts(fallback_message) if fallback_message

        error_msg = "Sentry SDK logging failed (#{error.class}: #{error.message}): #{message}".scrub(%q(<?>))
        error_msg += "\n#{error.backtrace.map { |line| line.scrub(%q(<?>)) }.join("\n")}" if error.backtrace

        $stderr.puts(error_msg)
      rescue StandardError
        # swallow everything – logging must never crash the app
      end

      module_function :log_to_stderr
      private_class_method :log_to_stderr
    end
  end
end
