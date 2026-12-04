# frozen_string_literal: true

require "digest"

module Sentry
  module Cron
    module Slug
      SLUG_HASH_LENGTH = 10

      module_function

      # Sanitize an already-formed key/name into a monitor slug.
      # Returns nil when nothing usable is left.
      def from(name)
        slug = name.to_s.downcase.gsub(/[^a-z0-9_-]+/, "-").sub(/\A-+/, "")
        slug = slug[0, MonitorCheckIns::MAX_SLUG_LENGTH]
        # rindex instead of /-+\z/, which backtracks on long runs of dashes.
        last = slug.rindex(/[^-]/)
        last && slug[0..last]
      end

      # Derive a monitor slug from a Ruby class name.
      #
      # @param name [String] fully-qualified class name
      # @param format [Symbol] +:mashed+ (downcase, no word breaks) or +:underscore+ (word breaks)
      # @return [String]
      def from_class_name(name, format: :mashed)
        case format
        when :underscore
          underscore_class_name(name)
        else
          mashed_class_name(name)
        end
      end

      # Current behavior: CamelCase -> lowercased token, +::+ -> +-+, right-truncated.
      def mashed_class_name(name)
        slug = name.to_s.gsub("::", "-").downcase
        slug[-MonitorCheckIns::MAX_SLUG_LENGTH..-1] || slug
      end

      # Rails-style underscore word breaks, +::+ -> +-+.
      # Long slugs keep a hash of the dropped prefix plus a readable tail.
      def underscore_class_name(name)
        slug = name.to_s
          .gsub("::", "-")
          .gsub(/([A-Z]{1,1000})([A-Z][a-z])/, '\1_\2')
          .gsub(/([a-z\d])([A-Z])/, '\1_\2')
          .downcase

        length = slug.length
        return slug if length <= MonitorCheckIns::MAX_SLUG_LENGTH

        # "#{hash}_#{tail}" must fit MAX_SLUG_LENGTH.
        drop_length = length + 1 + SLUG_HASH_LENGTH - MonitorCheckIns::MAX_SLUG_LENGTH
        # Look for the first word boundary at or past the minimum cut.
        boundary = slug.index(/[^_-][_-]/, drop_length - 2)
        cut = boundary ? boundary + 2 : drop_length

        hash = Digest::SHA256.hexdigest(slug[0, cut])[0, SLUG_HASH_LENGTH]
        "#{hash}_#{slug[cut..-1]}"
      end
    end
  end
end
