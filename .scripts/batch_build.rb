# frozen_string_literal: true

INTEGRATIONS = %w[sentry-agents sentry-rails sentry-sidekiq sentry-delayed_job sentry-resque sentry-opentelemetry sentry-yabeda]
GEMS = %w[sentry-ruby] + INTEGRATIONS

success = GEMS.map do |gem_name|
  puts(`cd #{gem_name}; make build`)
  $?.success?
end.all?

exit success ? 0 : 1
