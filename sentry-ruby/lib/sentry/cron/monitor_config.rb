# frozen_string_literal: true

require "sentry/cron/monitor_schedule"

module Sentry
  module Cron
    class MonitorConfig
      # The monitor schedule configuration
      # @return [MonitorSchedule::Crontab, MonitorSchedule::Interval]
      attr_accessor :schedule

      # How long (in minutes) after the expected checkin time will we wait
      # until we consider the checkin to have been missed.
      # @return [Integer, nil]
      attr_accessor :checkin_margin

      # How long (in minutes) is the checkin allowed to run for in in_progress
      # before it is considered failed.
      # @return [Integer, nil]
      attr_accessor :max_runtime

      # How many consecutive failed check-ins are tolerated before the monitor is marked failing.
      # @return [Integer, nil]
      attr_accessor :failure_tolerance

      # How many consecutive successful check-ins are needed before a failing monitor recovers.
      # @return [Integer, nil]
      attr_accessor :recovery_tolerance

      # tz database style timezone string
      # @return [String, nil]
      attr_accessor :timezone

      def initialize(schedule, checkin_margin: nil, max_runtime: nil, failure_tolerance: nil, recovery_tolerance: nil, timezone: nil)
        @schedule = schedule
        @checkin_margin = checkin_margin
        @max_runtime = max_runtime
        @failure_tolerance = failure_tolerance
        @recovery_tolerance = recovery_tolerance
        @timezone = timezone
      end

      def self.from_crontab(crontab, **options)
        new(MonitorSchedule::Crontab.new(crontab), **options)
      end

      def self.from_interval(num, unit, **options)
        return nil unless MonitorSchedule::Interval::VALID_UNITS.include?(unit)

        new(MonitorSchedule::Interval.new(num, unit), **options)
      end

      def to_h
        {
          schedule: schedule.to_h,
          checkin_margin: checkin_margin,
          max_runtime: max_runtime,
          failure_tolerance: failure_tolerance,
          recovery_tolerance: recovery_tolerance,
          timezone: timezone
        }.compact
      end
    end
  end
end
