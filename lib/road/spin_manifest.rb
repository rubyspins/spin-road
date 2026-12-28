# frozen_string_literal: true

# How road build takes in gems that bring C code, such as bcrypt. The app names them in a
# spin.toml, and the pinned compiler's own `spin flags` fetches them, compiles their C into
# a shared cache and prints the compiler flags. CRuby only, never required by an app.
#
#   manifest = Road::SpinManifest.find(app_dir)  # => path or nil
#   Road::SpinManifest.flags(manifest, spin: "/path/to/bin/spin", timeout: 180)
require "shellwords"
require "tempfile"
require_relative "build"
require_relative "setup_command"

class Road
  module SpinManifest
    # words: compiler arguments, only when ok. message: what went wrong, only when not.
    Result = Struct.new(:outcome, :seconds, :words, :message) do
      def ok? = outcome == :ok
    end

    # A manifest with only a name and a version, as Road's own, changes nothing in a build.
    USED = /^\s*(?:\[+\s*(?:dependencies|native|build|cext)\b|(?:sources|allocator)\s*=)/
    PAIRS = %w[-I --rbs --link].freeze

    # The spin.toml beside the entry file, else at the project root, that adds to a build.
    def self.find(dir)
      Build.app_dirs(dir).map { |d| File.join(d, "spin.toml") }
        .find { |path| File.file?(path) && File.read(path, encoding: "UTF-8").match?(USED) }
    end

    def self.flags(manifest, spin:, timeout:, offline: false, allow_native: false, env: ENV)
      unless File.executable?(spin)
        return Result.new(:failed, 0, nil, "#{manifest} needs #{spin}, which is missing: rebuild that Spinel checkout with make")
      end

      child_env = SetupCommand.child_env(env)
      child_env["SPIN_OFFLINE"] = "1" if offline
      child_env["SPIN_ALLOW_NATIVE_BUILD"] = "1" if allow_native
      dir = File.dirname(manifest)
      Tempfile.create("road-spin-flags") do |out|
        # No input: spin would wait for an answer about a gem's own build step.
        run = Build.run_group([child_env, spin, "flags"], timeout, chdir: dir, in: File::NULL, out: out.path)
        case run.outcome
        when :timeout
          Result.new(:timeout, run.seconds, nil, "the dependencies in #{manifest} exceeded the #{timeout}-second budget")
        when :failed
          hint = offline ? "; offline, they must be in spin.lock and the cache: run `#{spin} lock` in #{dir} once online" : ""
          Result.new(:failed, run.seconds, nil, "spin could not prepare the dependencies in #{manifest} (exit #{run.exit_status})#{hint}")
        else
          words = parse(File.read(out.path, encoding: "UTF-8"))
          next Result.new(:ok, run.seconds, words, nil) if words

          Result.new(:failed, run.seconds, nil, "spin printed compiler flags for #{manifest} that road-build does not know")
        end
      end
    end

    # The words of the one line spin prints, without --strict-require (road-build passes
    # that itself). nil for anything but the flags known here.
    def self.parse(text)
      words = Shellwords.split(text.lines.last.to_s)
      return nil unless words.shift == "--strict-require" && words.length.even?

      words.each_slice(2).all? { |flag, value| PAIRS.include?(flag) && !value.empty? } ? words : nil
    rescue ArgumentError # an unmatched quote
      nil
    end
  end
end
