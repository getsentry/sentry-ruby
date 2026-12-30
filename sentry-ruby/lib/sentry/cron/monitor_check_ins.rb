# frozen_string_literal: true

module Sentry
  module Cron
    module MonitorCheckIns
      MAX_SLUG_LENGTH = 50

      def self.with_check_in(slug, monitor_config: nil)
        check_in_id = Sentry.capture_check_in(slug,
                                              :in_progress,
                                              monitor_config: monitor_config)

        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        begin
          ret = yield
          duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start

          Sentry.capture_check_in(slug,
                                  :ok,
                                  check_in_id: check_in_id,
                                  duration: duration,
                                  monitor_config: monitor_config)

          ret
        rescue Exception
          duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start

          Sentry.capture_check_in(slug,
                                  :error,
                                  check_in_id: check_in_id,
                                  duration: duration,
                                  monitor_config: monitor_config)

          raise
        end
      end

      module Patch
        def perform(*args, **opts)
          slug = self.class.sentry_monitor_slug
          monitor_config = self.class.sentry_monitor_config

          MonitorCheckIns.with_check_in(slug, monitor_config: monitor_config) do
            # need to do this on ruby <= 2.6 sadly
            method(:perform).super_method.arity == 0 ? super() : super
          end
        end
      end

      module ClassMethods
        def sentry_monitor_check_ins(slug: nil, monitor_config: nil)
          if monitor_config && Sentry.configuration
            cron_config = Sentry.configuration.cron
            monitor_config.checkin_margin ||= cron_config.default_checkin_margin
            monitor_config.max_runtime ||= cron_config.default_max_runtime
            monitor_config.failure_tolerance ||= cron_config.default_failure_tolerance
            monitor_config.recovery_tolerance ||= cron_config.default_recovery_tolerance
            monitor_config.timezone ||= cron_config.default_timezone
          end

          @sentry_monitor_slug = slug
          @sentry_monitor_config = monitor_config

          prepend Patch
        end

        def sentry_monitor_slug(name: self.name)
          @sentry_monitor_slug ||= begin
            format = Sentry.configuration&.cron&.monitor_slug_format || :mashed
            Slug.from_class_name(name, format: format)
          end
        end

        def sentry_monitor_config
          @sentry_monitor_config
        end
      end

      def self.included(base)
        base.extend(ClassMethods)
      end
    end
  end
end
