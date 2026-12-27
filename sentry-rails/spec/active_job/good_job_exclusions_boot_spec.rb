# frozen_string_literal: true

require "spec_helper"

good_job_missing = "GoodJob is not bundled in this matrix cell" unless Gem.loaded_specs.key?("good_job")

RSpec.describe "GoodJob error reporting during Rails boot", skip: good_job_missing do
  before { require "good_job" }

  def boot_with_adapter(adapter)
    Sentry::Rails::Test::Application.define do |app|
      app.config.active_job.queue_adapter = adapter
      app.config.good_job.execution_mode = :external
      app.initializer :configure_sentry do
        Sentry.init do |config|
          config.dsn = "http://12345:67890@sentry.localdomain:3000/sentry/42"
          config.transport.transport_class = Sentry::DummyTransport
          config.background_worker_threads = 0
          config.enabled_patches.delete(:good_job_cron)
          yield config if block_given?
        end
      end
    end
  end

  def capture_errors
    concurrency = GoodJob::ActiveJobExtensions::Concurrency
    Sentry.capture_exception(concurrency::ConcurrencyExceededError.new)
    Sentry.capture_exception(concurrency::ThrottleExceededError.new)
    Sentry.capture_exception(RuntimeError.new("unrelated error"))

    sentry_events.flat_map { |event| extract_sentry_exceptions(event).map(&:type) }
  end

  it "suppresses retry-control errors when Rails uses GoodJob" do
    boot_with_adapter(:good_job)

    expect(ActiveJob::Base.queue_adapter).to be_a(ActiveJob::QueueAdapters::GoodJobAdapter)
    expect(capture_errors).to eq(["RuntimeError"])
  end

  it "suppresses retry-control errors when Rails uses a different adapter" do
    boot_with_adapter(:test)

    expect(ActiveJob::Base.queue_adapter).to be_a(ActiveJob::QueueAdapters::TestAdapter)
    expect(capture_errors).to eq(["RuntimeError"])
  end

  it "reports concurrency errors when the initializer removes only the concurrency exclusion" do
    boot_with_adapter(:good_job) do |config|
      config.excluded_exceptions.delete("GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError")
    end

    expect(capture_errors).to eq([
      "GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError",
      "RuntimeError"
    ])
  end

  it "reports both errors when the initializer removes both exclusions" do
    boot_with_adapter(:good_job) do |config|
      config.excluded_exceptions.delete("GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError")
      config.excluded_exceptions.delete("GoodJob::ActiveJobExtensions::Concurrency::ThrottleExceededError")
    end

    expect(capture_errors).to eq([
      "GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError",
      "GoodJob::ActiveJobExtensions::Concurrency::ThrottleExceededError",
      "RuntimeError"
    ])
  end
end
