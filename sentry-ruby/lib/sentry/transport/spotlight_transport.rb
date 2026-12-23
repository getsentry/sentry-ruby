# frozen_string_literal: true

require "net/http"
require "zlib"

module Sentry
  # Designed to just report events to Spotlight in development.
  class SpotlightTransport < HTTPTransport
    DEFAULT_SIDECAR_URL = "http://localhost:8969/stream"
    TIMEOUT = 2 # seconds
    RETRY_DELAY = 2 # seconds

    def initialize(configuration)
      super
      @sidecar_url = configuration.spotlight.is_a?(String) ? configuration.spotlight : DEFAULT_SIDECAR_URL
      @send_client_reports = false # What happens here must not count as lost
      @retry_at = nil
      @failing = false

      log_debug("[Spotlight] initialized for url #{@sidecar_url}")
    end

    # The URL's path can name a session of the Spotlight server, so it's kept.
    def endpoint
      path = URI(@sidecar_url).path
      ["", "/"].include?(path) ? "/stream" : path
    end

    # Never raises, because a failure here must not affect what the DSN gets.
    def send_data(data)
      return if @retry_at && Time.now < @retry_at

      super
      @retry_at = nil
      @failing = false
    rescue StandardError => e
      log_warn("[Spotlight] Failed to send to #{@sidecar_url}: #{e.message}") unless @failing
      @failing = true
    end

    def on_error
      @retry_at = Time.now + RETRY_DELAY
    end

    # Similar to HTTPTransport connection, but does not support Proxy
    def conn
      sidecar = URI(@sidecar_url)
      connection = ::Net::HTTP.new(sidecar.hostname, sidecar.port, nil)
      connection.use_ssl = sidecar.scheme == "https"
      connection.open_timeout = TIMEOUT
      connection.write_timeout = TIMEOUT
      connection.read_timeout = TIMEOUT
      # The Net::HTTP patch only knows the DSN's host, so tell it not to instrument these requests
      connection.define_singleton_method(:from_sentry_sdk?) { true }
      connection
    end
  end
end
