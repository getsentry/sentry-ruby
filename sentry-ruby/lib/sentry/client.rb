# frozen_string_literal: true

require "sentry/transport"
require "sentry/log_event"
require "sentry/log_event_buffer"
require "sentry/metric_event"
require "sentry/metric_event_buffer"
require "sentry/utils/uuid"
require "sentry/utils/encoding_helper"

module Sentry
  class Client
    include LoggingHelper
    include CallbackHelper

    # The Transport object that'll send events for the client.
    # @return [Transport]
    attr_reader :transport

    # The Transport object that'll send events for the client.
    # @return [SpotlightTransport, nil]
    attr_reader :spotlight_transport

    # @!visibility private
    attr_reader :log_event_buffer

    # @!visibility private
    attr_reader :metric_event_buffer

    # @!macro configuration
    attr_reader :configuration

    # @param configuration [Configuration]
    def initialize(configuration)
      @configuration = configuration
      @sdk_logger = configuration.sdk_logger

      if transport_class = configuration.transport.transport_class
        @transport = transport_class.new(configuration)
      else
        @transport =
          case configuration.dsn&.scheme
          when "http", "https"
            HTTPTransport.new(configuration)
          else
            DummyTransport.new(configuration)
          end
      end

      @spotlight_transport = SpotlightTransport.new(configuration) if configuration.spotlight

      @log_event_buffer = LogEventBuffer.new(configuration, self)

      @metric_event_buffer = MetricEventBuffer.new(configuration, self)
    end

    # Applies the given scope's data to the event and sends it to Sentry.
    # @param event [Event] the event to be sent.
    # @param scope [Scope] the scope with contextual data that'll be applied to the event before it's sent.
    # @param hint [Hash] the hint data that'll be passed to `before_send` callback and the scope's event processors.
    # @param sampled [Boolean] false sends the event to Spotlight only. It must already be counted as lost.
    # @return [Event, nil]
    def capture_event(event, scope, hint = {}, sampled = true)
      return unless configuration.sending_allowed?

      if event.is_a?(ErrorEvent) && !configuration.sample_allowed?
        transport.record_lost_event(:sample_rate, "error")
        sampled = false
      end

      return unless sampled || spotlight_transport

      losses = transport if sampled

      data_category = Envelope::Item.data_category(event.type)

      is_transaction = event.is_a?(TransactionEvent)
      spans_before = is_transaction ? event.spans.size : 0

      event = scope.apply_to_event(event, hint)

      if event.nil?
        log_debug("Discarded event because one of the event processors returned nil")
        losses&.record_lost_event(:event_processor, data_category)
        losses&.record_lost_event(:event_processor, "span", num: spans_before + 1) if is_transaction
        return
      elsif is_transaction
        spans_delta = spans_before - event.spans.size
        losses&.record_lost_event(:event_processor, "span", num: spans_delta) if spans_delta > 0
      end

      if configuration.background_worker_threads != 0 && hint.fetch(:background, true)
        unless dispatch_background_event(event, hint, sampled)
          losses&.record_lost_event(:queue_overflow, data_category)
          losses&.record_lost_event(:queue_overflow, "span", num: spans_before + 1) if is_transaction
        end
      else
        event = send_event(event, hint, sampled)
      end

      event if sampled
    rescue => e
      log_error("Event capturing failed", e, debug: configuration.debug)
      nil
    end

    # Buffer a log event to be sent later with other logs in a single envelope
    # @param event [LogEvent] the log event to be buffered
    # @return [LogEvent]
    def buffer_log_event(event, scope)
      return unless event.is_a?(LogEvent)
      @log_event_buffer.add_item(scope.apply_to_telemetry(event))
      event
    end

    # Buffer a metric event to be sent later with other metrics in a single envelope
    # @param event [MetricEvent] the metric event to be buffered
    # @return [MetricEvent]
    def buffer_metric_event(event, scope)
      return unless event.is_a?(MetricEvent)
      event = scope.apply_to_telemetry(event)
      @metric_event_buffer.add_item(event)
      event
    end

    # Capture an envelope directly.
    # @param envelope [Envelope] the envelope to be captured.
    # @return [void]
    def capture_envelope(envelope)
      Sentry.background_worker.perform { send_envelope(envelope) }
    end

    # Flush pending events to Sentry.
    # @return [void]
    def flush
      transport.flush if configuration.sending_to_dsn_allowed?
      spotlight_transport.flush if spotlight_transport
      @log_event_buffer.flush
      @metric_event_buffer.flush
    end

    # Initializes an Event object with the given exception. Returns `nil` if the exception's class is excluded from reporting.
    # @param exception [Exception] the exception to be reported.
    # @param hint [Hash] the hint data that'll be passed to `before_send` callback and the scope's event processors.
    # @return [Event, nil]
    def event_from_exception(exception, hint = {})
      return unless @configuration.sending_allowed?

      ignore_exclusions = hint.delete(:ignore_exclusions) { false }
      return if !ignore_exclusions && !@configuration.exception_class_allowed?(exception)

      integration_meta = Sentry.integrations[hint[:integration]]
      mechanism = hint.delete(:mechanism) { Mechanism.new }

      ErrorEvent.new(configuration: configuration, integration_meta: integration_meta).tap do |event|
        event.add_exception_interface(exception, mechanism: mechanism)
        event.add_threads_interface(crashed: true)
        event.level = :error
      end
    end

    # Initializes an Event object with the given message.
    # @param message [String] the message to be reported.
    # @param hint [Hash] the hint data that'll be passed to `before_send` callback and the scope's event processors.
    # @return [Event]
    def event_from_message(message, hint = {}, backtrace: nil)
      return unless @configuration.sending_allowed?

      integration_meta = Sentry.integrations[hint[:integration]]
      event = ErrorEvent.new(configuration: configuration, integration_meta: integration_meta, message: message)
      event.add_threads_interface(backtrace: backtrace || caller)
      event.level = :error
      event
    end

    # Initializes a CheckInEvent object with the given options.
    #
    # @param slug [String] identifier of this monitor
    # @param status [Symbol] status of this check-in, one of {CheckInEvent::VALID_STATUSES}
    # @param hint [Hash] the hint data that'll be passed to `before_send` callback and the scope's event processors.
    # @param duration [Integer, nil] seconds elapsed since this monitor started
    # @param monitor_config [Cron::MonitorConfig, nil] configuration for this monitor
    # @param check_in_id [String, nil] for updating the status of an existing monitor
    #
    # @return [Event]
    def event_from_check_in(
      slug,
      status,
      hint = {},
      duration: nil,
      monitor_config: nil,
      check_in_id: nil
    )
      return unless configuration.sending_allowed?

      CheckInEvent.new(
        configuration: configuration,
        integration_meta: Sentry.integrations[hint[:integration]],
        slug: slug,
        status: status,
        duration: duration,
        monitor_config: monitor_config,
        check_in_id: check_in_id
      )
    end

    # Initializes a LogEvent object with the given message and options
    #
    # @param message [String] the log message
    # @param level [Symbol] the log level (:trace, :debug, :info, :warn, :error, :fatal)
    # @param options [Hash] additional options
    # @option options [Array] :parameters Array of values to replace template tokens in the message
    #
    # @return [LogEvent] the created log event
    def event_from_log(message, level:, **options)
      return unless configuration.sending_allowed?

      attributes = options.reject { |k, _| k == :level || k == :severity || k == :origin }
      origin = options[:origin]
      body = Utils::EncodingHelper.safe_utf_8_string(message)

      sanitized_attributes = attributes.transform_values do |value|
        if value.is_a?(String)
          Utils::EncodingHelper.safe_utf_8_string(value)
        else
          value
        end
      end

      LogEvent.new(level: level, body: body, attributes: sanitized_attributes, origin: origin)
    end

    # Initializes an Event object with the given Transaction object.
    # @param transaction [Transaction] the transaction to be recorded.
    # @return [TransactionEvent]
    def event_from_transaction(transaction)
      TransactionEvent.new(configuration: configuration, transaction: transaction)
    end

    # @!macro send_event
    def send_event(event, hint = nil, sampled = true)
      losses = transport if sampled
      data_category = Envelope::Item.data_category(event.type)
      spans_before = event.is_a?(TransactionEvent) ? event.spans.size : 0

      if event.is_a?(ErrorEvent) && configuration.before_send
        event = safe_dispatch_callback(
          "before_send",
          configuration.before_send,
          [event, hint]
        )

        if !event.is_a?(ErrorEvent)
          # Avoid serializing the event object in this case because we aren't sure what it is and what it contains
          log_debug(<<~MSG)
            Discarded event because before_send didn't return a Sentry::ErrorEvent object but an instance of #{event.class}
          MSG
          losses&.record_lost_event(:before_send, data_category)
          return
        end
      end

      if event.is_a?(TransactionEvent) && configuration.before_send_transaction
        event = safe_dispatch_callback(
          "before_send_transaction",
          configuration.before_send_transaction,
          [event, hint]
        )

        if !event.is_a?(TransactionEvent)
          # Avoid serializing the event object in this case because we aren't sure what it is and what it contains
          log_debug(<<~MSG)
            Discarded event because before_send_transaction didn't return a Sentry::TransactionEvent object but an instance of #{event.class}
          MSG
          losses&.record_lost_event(:before_send, "transaction")
          losses&.record_lost_event(:before_send, "span", num: spans_before + 1)
          return
        end

        spans_after = event.is_a?(TransactionEvent) ? event.spans.size : 0
        spans_delta = spans_before - spans_after
        losses&.record_lost_event(:before_send, "span", num: spans_delta) if spans_delta > 0
      end

      if event.is_a?(CheckInEvent) && configuration.before_send_check_in
        event = safe_dispatch_callback(
          "before_send_check_in",
          configuration.before_send_check_in,
          [event, hint]
        )

        if !event.is_a?(CheckInEvent)
          # Avoid serializing the event object in this case because we aren't sure what it is and what it contains
          log_debug(<<~MSG)
            Discarded event because before_send_check_in didn't return a Sentry::CheckInEvent object but an instance of #{event.class}
          MSG
          losses&.record_lost_event(:before_send, data_category)
          return
        end
      end

      begin
        transport.send_event(event) if sampled && configuration.sending_to_dsn_allowed?
      ensure
        spotlight_transport.send_event(event) if spotlight_transport
      end

      event
    rescue => e
      log_error("Event sending failed", e, debug: configuration.debug)
      losses&.record_lost_event(:network_error, data_category)
      losses&.record_lost_event(:network_error, "span", num: spans_before + 1) if event.is_a?(TransactionEvent)
      raise
    end

    # Send an envelope directly to Sentry.
    # @param envelope [Envelope] the envelope to be sent.
    # @return [void]
    def send_envelope(envelope)
      # Each transport removes the items that its own server rate-limits
      spotlight_envelope = envelope.dup if spotlight_transport

      begin
        transport.send_envelope(envelope) if configuration.sending_to_dsn_allowed?
      ensure
        spotlight_transport.send_envelope(spotlight_envelope) if spotlight_transport
      end
    rescue => e
      log_error("Envelope sending failed", e, debug: configuration.debug)

      envelope.items.each do |item|
        transport.record_lost_event(
          :network_error,
          item.data_category,
          num: item.item_count,
          num_bytes: item.lost_event_byte_size
        )
      end

      raise
    end

    private

    def dispatch_background_event(event, hint, sampled)
      Sentry.background_worker.perform do
        send_event(event, hint, sampled)
      end
    end
  end
end
