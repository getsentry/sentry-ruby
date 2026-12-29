# frozen_string_literal: true

require "sentry/utils/filename_cache"

module Sentry
  class StacktraceBuilder
    # @return [String]
    attr_reader :project_root

    # @return [Regexp, nil]
    attr_reader :app_dirs_pattern

    # @return [LineCache]
    attr_reader :linecache

    # @return [Integer, nil]
    attr_reader :context_lines

    # @return [Proc, nil]
    attr_reader :backtrace_cleanup_callback

    # @return [Boolean]
    attr_reader :strip_backtrace_load_path

    # @return [FilenameCache]
    attr_reader :filename_cache

    # @param project_root [String]
    # @param app_dirs_pattern [Regexp, nil]
    # @param linecache [LineCache]
    # @param context_lines [Integer, nil]
    # @param backtrace_cleanup_callback [Proc, nil]
    # @param strip_backtrace_load_path [Boolean]
    # @see Configuration#project_root
    # @see Configuration#app_dirs_pattern
    # @see Configuration#linecache
    # @see Configuration#context_lines
    # @see Configuration#backtrace_cleanup_callback
    # @see Configuration#strip_backtrace_load_path
    def initialize(
      project_root:,
      app_dirs_pattern:,
      linecache:,
      context_lines:,
      backtrace_cleanup_callback: nil,
      strip_backtrace_load_path: true
    )
      @project_root = project_root
      @app_dirs_pattern = app_dirs_pattern
      @linecache = linecache
      @context_lines = context_lines
      @backtrace_cleanup_callback = backtrace_cleanup_callback
      @strip_backtrace_load_path = strip_backtrace_load_path
      @in_app_pattern = Regexp.new("^(#{project_root}/)?#{app_dirs_pattern}") if app_dirs_pattern
      @filename_cache = FilenameCache.new(project_root)
    end

    # Generates a StacktraceInterface with the given backtrace.
    # You can pass a block to customize/exclude frames:
    #
    # @example
    #   builder.build(backtrace) do |frame|
    #     if frame.module.match?(/a_gem/)
    #       nil
    #     else
    #       frame
    #     end
    #   end
    # @param backtrace [Array<String>]
    # @param exception [Exception, nil] Source of the first frame's column on Ruby 4.1+.
    # @param frame_callback [Proc]
    # @yieldparam frame [StacktraceInterface::Frame]
    # @return [StacktraceInterface]
    def build(backtrace:, exception: nil, &frame_callback)
      parsed_lines = parse_backtrace_lines(backtrace)

      # Build frames in reverse order, skipping lines without files
      # Single pass instead of select + reverse + map + compact
      frames = []
      i = parsed_lines.size - 1
      while i >= 0
        line = parsed_lines[i]
        i -= 1
        next unless line.file

        frame = convert_parsed_line_into_frame(line)
        frame = frame_callback.call(frame) if frame_callback
        frames << frame if frame
      end

      set_exception_column(frames.last, exception)
      StacktraceInterface.new(frames: frames)
    end

    private

    def set_exception_column(frame, exception)
      return unless exception && Thread::Backtrace::Location.method_defined?(:source_range)
      return unless frame&.context_line

      location = exception.backtrace_locations&.first
      return unless location && location.lineno == frame.lineno && location.path == frame.abs_path

      range = location.source_range
      return unless range&.start_line == frame.lineno

      frame.colno = range.start_column + 1
    rescue StandardError, SyntaxError
      # Source files may have changed or disappeared since the exception was raised.
      nil
    end

    def convert_parsed_line_into_frame(line)
      frame = StacktraceInterface::Frame.new(project_root, line, strip_backtrace_load_path, filename_cache: @filename_cache)
      frame.set_context(linecache, context_lines) if context_lines
      frame
    end

    def parse_backtrace_lines(backtrace)
      Backtrace.parse(
        backtrace, project_root, app_dirs_pattern,
        in_app_pattern: @in_app_pattern, &backtrace_cleanup_callback
      ).lines
    end
  end
end
