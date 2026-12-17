# frozen_string_literal: true

require "sentry/rails/active_job_extension"

module Sentry
  module Rails
    class GoodJobExtension < ActiveJobExtension
      def capture_exception(job:, exception:, **context)
        return unless Sentry.initialized?

        super(job: job, exception: exception, default_contexts: good_job_error_context(job), **context)
      end

      private

      def good_job_error_context(job)
        return {} unless Sentry.configuration.data_collection.queues

        labels = collect_good_job_metadata("labels") do
          Array(job.good_job_labels) if job.respond_to?(:good_job_labels)
        end
        concurrency_key = collect_good_job_metadata("concurrency key") do
          next unless job.class.respond_to?(:good_job_concurrency_config) && job.class.good_job_concurrency_config.present?

          job.good_job_concurrency_key.presence if job.respond_to?(:good_job_concurrency_key)
        end

        metadata = { labels: labels, concurrency_key: concurrency_key }.compact
        metadata.empty? ? {} : { active_job: metadata }
      end

      def collect_good_job_metadata(field)
        yield
      rescue StandardError
        log_good_job_metadata_failure(field)
        nil
      end

      def log_good_job_metadata_failure(field)
        Sentry.sdk_logger&.error("sentry-rails: failed to collect Good Job #{field}")
      rescue StandardError
        nil
      end
    end

    register_active_job_extension(:good_job, GoodJobExtension.new)
  end
end
