# frozen_string_literal: true

require "ruby_llm"
require "sentry-ruby"
require "sentry/integrable"
require "sentry/ai/version"
require "sentry/span/data_conventions"
require "sentry/ai/ruby_llm/instrumenter"

module Sentry
  module AI
    extend Sentry::Integrable

    register_integration name: "ai", version: Sentry::AI::VERSION

    module RubyLLM
      def self.install(ruby_llm_config = ::RubyLLM.config)
        Instrumenter.install(ruby_llm_config)
      end
    end
  end
end

Sentry::Configuration.after(:configured) { Sentry::AI::RubyLLM.install }
