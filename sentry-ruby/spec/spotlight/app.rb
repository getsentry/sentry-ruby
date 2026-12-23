# frozen_string_literal: true

# Test app for the Spotlight job in .github/workflows/tests.yml
require "net/http"
require "sentry-ruby"

Sentry.init do |config|
  if (rate = ENV["TEST_SAMPLE_RATE"])
    config.sample_rate = config.traces_sample_rate = Float(rate)
  end
  if (value = ENV["TEST_SPOTLIGHT"])
    config.spotlight = { "true" => true, "false" => false }.fetch(value, value)
  end
end

Integer(ENV.fetch("TEST_ROUNDS")).times do |round|
  sleep 1 if round.positive?
  transaction = Sentry.start_transaction(name: "test-span", op: "test")
  Sentry.get_current_scope.set_span(transaction) if transaction
  begin
    raise "test-error #{round}"
  rescue => error
    Sentry.capture_exception(error)
  end
  Sentry.logger.info("test-log")
  Sentry.metrics.count("test-metric", value: 1)
  Net::HTTP.get(URI(ENV.fetch("TEST_REQUEST_URL")))
  transaction&.finish
end
Sentry.close
