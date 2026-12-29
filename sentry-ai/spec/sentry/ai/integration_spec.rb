# frozen_string_literal: true

require "spec_helper"

RSpec.describe Sentry::AI do
  it "registers the integration" do
    expect(Sentry.integrations["ai"]).to eq(
      name: "sentry.ruby.ai",
      version: Sentry::AI::VERSION
    )
  end
end
