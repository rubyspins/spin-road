# frozen_string_literal: true

require "rbconfig"
require "tmpdir"
require "time"
require_relative "build"
require_relative "toolchain"

class Road
  # One background road-build at a time. DevServer owns the source snapshot and
  # calls tick only after observing that it has not changed.
  # :reek:TooManyInstanceVariables
  class NativeCheck
    DEBOUNCE = 0.25
    STOP_TIMEOUT = 3.0
    BUILD = File.expand_path("../../bin/road-build", __dir__).freeze

    BuildRun = Struct.new(:pid, :generation, :started_at)

    def initialize(dir:, entry:, env:, build_args:, &reporter)
      @dir = dir
      entry = File.join(File.dirname(entry), "server.rb") if entry.end_with?(".ru")
      unless entry.end_with?(".rb") && File.file?(File.expand_path(entry, dir))
        raise ArgumentError, "--check-native requires a Ruby entry file (pass ENTRY.rb or add server.rb beside the Rack entry)"
      end

      toolchain = Toolchain.resolve(env:)
      raise ArgumentError, "cannot start --check-native: #{toolchain.detail}; check with road doctor" unless toolchain.ok?

      @build_args = [entry, "--offline", "--no-assets", *build_args]
      @env = env.merge("SPINEL_ROOT" => toolchain.root)
      @reporter = reporter
      @generation = 1
      @last_success = "none"
    end

    def invalidate
      @generation += 1
      @due_at = nil
      report(:out, "sources changed (generation #{@generation}); previous native result is out of date")
    end

    def schedule = (@due_at = Build.now + DEBOUNCE)

    def tick
      finish if @running
      start if !@running && @due_at && Build.now >= @due_at
    end

    def stop
      stop_running if @running
    ensure
      @running = nil
      FileUtils.remove_entry(@workspace) if @workspace
      @workspace = nil
    end

    private

    def stop_running
      pid = @running.pid
      terminate(pid)
      deadline = Build.now + STOP_TIMEOUT
      until Process.waitpid(pid, Process::WNOHANG)
        return Build.stop_group(pid) if Build.now >= deadline

        sleep 0.02
      end
    end

    def start
      @due_at = nil
      @workspace ||= Dir.mktmpdir(".road-native-")
      output = File.join(@workspace, "app")
      log = File.join(@workspace, "build.log")
      started_at = Build.now
      ruby = [RbConfig.ruby]
      ruby << "-rbundler/setup" if File.file?(File.join(@dir, "Gemfile"))
      pid = Process.spawn(@env.merge("TMPDIR" => @workspace), *ruby, BUILD, *@build_args, "-o", output,
        chdir: @dir, in: File::NULL, out: log, err: %i[child out], pgroup: true, unsetenv_others: true)
      @running = BuildRun.new(pid, @generation, started_at)
      report(:out, "checking native build for generation #{@generation}")
    rescue SystemCallError => e
      report(:err, "could not start native check (#{e.message})")
    end

    def finish
      run = @running
      _, status = Process.wait2(run.pid, Process::WNOHANG)
      return unless status

      @running = nil
      if run.generation != @generation
        report(:out, "discarded native result for generation #{run.generation}")
      elsif status.success?
        @last_success = "generation #{run.generation} at #{Time.now.utc.iso8601}"
        seconds = (Build.now - run.started_at).round(2)
        report(:out, "native build passed for generation #{run.generation} (#{seconds}s)")
      else
        # Keep compiler diagnostics, including road-build's retry and dependency hints.
        File.foreach(File.join(@workspace, "build.log")) { |line| @reporter.call(:err, line.chomp) }
        report(:err, "native build failed for generation #{run.generation}")
      end
    end

    def terminate(pid)
      Process.kill("TERM", -pid)
    rescue Errno::ESRCH
      nil
    end

    def report(stream, message) = @reporter.call(stream, "#{message}; runtime CRuby/Rack; last successful native check: #{@last_success}")
  end
end
