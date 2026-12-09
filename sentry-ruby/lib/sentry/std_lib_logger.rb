# frozen_string_literal: true

module Sentry
  # Ruby Logger support Add commentMore actions
  # intercepts any logger instance and send the log to Sentry too.
  module StdLibLogger
    include CallbackHelper

    SEVERITY_MAP = {
      0 => :debug,
      1 => :info,
      2 => :warn,
      3 => :error,
      4 => :fatal
    }.freeze

    ORIGIN = "auto.log.ruby.std_logger"

    def add(severity, message = nil, progname = nil, &block)
      result = super

      return unless Sentry.initialized? && Sentry.get_current_hub

      # Only process logs that meet or exceed the logger's level
      return result if severity < level

      configuration = Sentry.configuration
      return result if configuration.sdk_logger_output?(self)

      # exclude sentry SDK logs -- to prevent recursive log action,
      # do not process internal logs again
      if message.nil? && progname != Sentry::Logger::PROGNAME

        # handle different nature of Ruby Logger class:
        # inspo from Sentry::Breadcrumb::SentryLogger
        if block_given?
          message = yield
        else
          message = progname
        end

        message = message.to_s.strip

        if !message.nil? && message != Sentry::Logger::PROGNAME && method = SEVERITY_MAP[severity]
          if filter = configuration.std_lib_logger_filter
            return result unless safe_dispatch_callback(
              "std_lib_logger_filter",
              filter,
              [self, message, method]
            )
          end

          Sentry.logger.send(method, message, origin: ORIGIN)
        end
      end

      result
    end
  end
end

Sentry.register_patch(:logger) do
  ::Logger.prepend(Sentry::StdLibLogger)
end
