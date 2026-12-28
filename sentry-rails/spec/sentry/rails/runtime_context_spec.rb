# frozen_string_literal: true

RSpec.describe "Runtime context when Rails enables YJIT", isolate: true do
  before do
    skip "Rails doesn't enable YJIT" if Rails.gem_version < Gem::Version.new("7.2")
    skip "YJIT can't be enabled at runtime" unless defined?(RubyVM::YJIT.enable)
    skip "YJIT is already enabled" if RubyVM::YJIT.enabled?
  end

  def runtime_versions
    Sentry.capture_message("main thread")
    Thread.new { Sentry.capture_message("new thread") }.join

    sentry_events.map { |event| event.contexts.dig(:runtime, :version) }
  end

  it "reports YJIT on the main thread and new threads" do
    make_basic_app { |_, app| app.config.yjit = true }

    expect(runtime_versions).to match([/\+YJIT/, /\+YJIT/])
  end

  it "keeps a runtime context set by the user" do
    make_basic_app do |_, app|
      app.config.yjit = true
      app.config.after_initialize { Sentry.set_context(:runtime, { name: "custom", version: "1.0" }) }
    end

    expect(runtime_versions).to eq(["1.0", "1.0"])
  end
end
