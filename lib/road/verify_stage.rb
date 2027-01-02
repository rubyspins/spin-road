# What road verify says about a stage, and how it runs a command for one. CRuby only, never
# required by an app.
require_relative "frozen_literals"

class Road
  module Verify
    # skipped does not apply to this app, or was not asked for. not_run was needed.
    Stage = Struct.new(:stage, :outcome, :location, :evidence, :next, :seconds) do
      def self.passed(evidence) = new(nil, :passed, nil, evidence, nil)
      def self.skipped(evidence) = new(nil, :skipped, nil, evidence, nil)
      def self.failed(location, evidence, todo) = new(nil, :failed, location, evidence, todo)
      def self.not_run(evidence, todo, location = nil) = new(nil, :not_run, location, evidence, todo)
      def self.waits(cause) = not_run("waits for #{cause}", "fix #{cause}, then run road verify again")

      def good? = %i[passed skipped].include?(outcome)
    end

    # What a command left: its exit status, or :timed_out, and its output.
    class Ran
      RAISED = /\([\w:]*(?:Error|Exception)\)/
      # The lines that say what is wrong, the most telling kind first.
      TELLING = [/^FAIL/, RAISED, /^road/, /error|failed|can't|cannot/i].freeze

      attr_reader :status, :output

      # The telling lines of an output, or its last ones.
      def self.telling(output, dir)
        lines = output.lines.map(&:strip).reject { |line| line.empty? || line.start_with?("ok ") }
        found = TELLING.lazy.map { |kind| lines.grep(kind).first(3) }.find(&:any?) || lines.last(3)
        found.map { |line| line.gsub("#{dir}/", "").sub(%r{\A/.*?:in '.*?': }, "")[0, 300] }.join(" | ")
      end

      def initialize(status, output, dir, timeout)
        @status = status
        @output = output
        @dir = dir
        @timeout = timeout
      end

      def ok? = status == 0
      def timed_out? = status == :timed_out
      def telling = self.class.telling(output, @dir)

      # The stage it makes: evidence is for when it passed, todo for when it did not.
      def stage(location, evidence, todo)
        return stopped(location) if timed_out?

        ok? ? Stage.passed(evidence) : Stage.failed(location, telling, todo)
      end

      def stopped(location)
        last = output.lines.map(&:strip).reject(&:empty?).last.to_s[0, 300]
        Stage.new(nil, :timed_out, location, "stopped after #{@timeout} seconds. #{last}".strip,
          "find what hangs, or give it longer: road verify --timeout #{@timeout * 2}")
      end
    end

    # Runs commands without a shell, in the app's own bundle and with nothing to read.
    class Runner
      GRACE = 2 # seconds that a stopped command has to clean up

      # env is added to each command's environment, and a nil in it takes a variable away.
      def initialize(dir, env, log:, timeout:)
        @dir = dir
        @env = FrozenLiterals.env(defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h).merge(
          "BUNDLE_GEMFILE" => File.join(dir, "Gemfile"), "ROAD_OFFLINE" => "1"
        ).merge(env)
        @log = log
        @timeout = timeout
      end

      def run(*argv, env: {})
        pid = Process.spawn(@env.merge(env).compact, *argv, chdir: @dir, unsetenv_others: true, pgroup: true,
          in: File::NULL, out: @log, err: %i[child out])
        Ran.new(wait(pid), File.read(@log, encoding: "UTF-8").scrub, @dir, @timeout)
      end

      private

      def wait(pid)
        deadline = now + @timeout
        until (done = Process.wait2(pid, Process::WNOHANG))
          return :timed_out if now > deadline

          sleep 0.05
        end
        done.last.exitstatus || (128 + done.last.termsig)
      ensure
        stop(pid)
      end

      # What a command started ends with it, also after Ctrl-C. road-build runs the compiler in a
      # group of its own, and ends it when it gets a TERM.
      def stop(pid)
        deadline = now + GRACE
        alive = signal("TERM", pid)
        while alive && now < deadline
          sleep 0.05
          reap(pid)
          alive = signal(0, pid)
        end
        signal("KILL", pid)
        reap(pid, 0)
      end

      # Is anything left in the group?
      def signal(name, pid)
        Process.kill(name, -pid)
        true
      rescue Errno::ESRCH, Errno::EPERM
        false
      end

      def reap(pid, flags = Process::WNOHANG)
        Process.wait(pid, flags)
      rescue Errno::ECHILD
        nil
      end

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
