# frozen_string_literal: true

module Sentry
  module Sidekiq
    module Cron
      module Helpers
        SECONDS_FIELD = %r{\A[\d*,/-]+\z}
        WEEKDAY_FIELD = %r{\A(?:[\d*?,/#%&-]|sun|mon|tue|wed|thu|fri|sat|l)+\z}i
        UTC_OFFSET = /\A[+-]\d{2}:?\d{2}\z/

        # This is used by Cron::Job and Scheduler
        def self.monitor_config(cron)
          cron_parts = cron.strip.split(" ")

          timezone = cron_parts.pop if cron_parts.length > 5 && !seconds_crontab?(cron_parts)

          if seconds_crontab?(cron_parts)
            # Sentry crontabs have minute precision, so sub-minute schedules can't be represented
            return unless cron_parts.shift.match?(/\A\d+\z/)
          elsif timezone.nil?
            return Sentry::Cron::MonitorConfig.from_crontab(cron)
          end

          Sentry::Cron::MonitorConfig.from_crontab(cron_parts.join(" "), timezone: timezone)
        end

        # Fugit, used by both sidekiq-cron and sidekiq-scheduler, accepts an optional leading seconds field
        def self.seconds_crontab?(cron_parts)
          cron_parts.length == 6 &&
            cron_parts.first.match?(SECONDS_FIELD) &&
            cron_parts.last.match?(WEEKDAY_FIELD) &&
            !cron_parts.last.match?(UTC_OFFSET)
        end
        private_class_method :seconds_crontab?
      end
    end
  end
end
