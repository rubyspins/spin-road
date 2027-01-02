# The app's bin/check for road verify, and proof that it ran every test: the output it writes
# for each one, build/NAME-ruby.txt or build/NAME-native.txt. CRuby only, never required by an app.
require "fileutils"
require_relative "verify_stage"

class Road
  module Verify
    class Tests
      AGAIN = "correct it, then run road verify again"
      FAILING = /^FAIL|#{Ran::RAISED}|[1-9]\d* checks? failed/

      # The variables that name a test's database. Tests that Road wrote up to 0.19 delete the one
      # their variable names, and use one in build/ without it.
      def self.databases(dir)
        Dir.glob(File.join(dir, "test/**/*.rb")).flat_map do |file|
          File.read(file, encoding: "UTF-8").scrub.scan(%r{ENV\.fetch\(\s*["'](\w+)["'],\s*["']build/}).flatten
        end.uniq
      end

      def initialize(dir, runner, runtime)
        @dir = dir
        @runner = runner
        @runtime = runtime
        @names = Dir.glob(File.join(dir, "test/*_test.rb")).map { |file| File.basename(file, ".rb") }
      end

      # env is added to bin/check's. Without SPINEL_ROOT in it, the tests run on Ruby only.
      def stage(env = {})
        return Stage.not_run("there is no test/*_test.rb", "write a test in test/", "test") if @names.empty?

        check = File.join(@dir, "bin/check")
        return Stage.not_run("there is no bin/check", "copy bin/check from a new app (road new)", "bin/check") unless File.file?(check)

        FileUtils.rm_f(@names.map { |name| output(name) })
        hidden = self.class.databases(@dir).to_h { |variable| [variable, nil] }
        judge(@runner.run("/bin/sh", check, env: { "SPINEL_ROOT" => nil, **hidden, **env }))
      end

      private

      def judge(ran)
        return ran.stopped(last_started) if ran.timed_out?

        missing = @names.reject { |name| ran?(name) }
        return failure(ran, missing) unless ran.ok?
        return Stage.passed("#{@names.size} of #{@names.size} test files ran") if missing.empty?

        Stage.not_run("bin/check succeeded, but only #{@names.size - missing.size} of #{@names.size} test files ran " \
                      "(no #{shown(missing.first)})", "make bin/check run every test/*_test.rb, as a new app's does", "test/#{missing.first}.rb")
      end

      def failure(ran, missing)
        name = (@names - missing).find { |test| read(test).match?(FAILING) }
        return Stage.failed("test/#{name}.rb", evidence(name), AGAIN) if name
        return Stage.failed("bin/check", ran.telling, AGAIN) if missing.empty?

        Stage.failed("test/#{missing.first}.rb", "#{"did not build or " if native?}did not run. #{ran.telling}", AGAIN)
      end

      # The native tests only run when the same tests passed on Ruby.
      def evidence(name) = "#{"passes on Ruby and fails natively. " if native?}#{Ran.telling(read(name), @dir)} (all of it: #{shown(name)})"

      def last_started
        started = @names.select { |name| File.file?(output(name)) }
        started.empty? ? "bin/check" : "test/#{started.max_by { |name| File.mtime(output(name)) }}.rb"
      end

      def native? = @runtime == "native"
      def shown(name) = "build/#{name}-#{@runtime}.txt"
      def output(name) = File.join(@dir, shown(name))
      def read(name) = File.read(output(name), encoding: "UTF-8").scrub
      def ran?(name) = File.file?(output(name)) && (!native? || File.executable?(File.join(@dir, "build", name)))
    end
  end
end
