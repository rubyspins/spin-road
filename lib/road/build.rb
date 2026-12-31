# frozen_string_literal: true

# How road-build runs the compiler: within a time budget, writing beside the output and
# swapping it in only on success. CRuby only (bin/road-build), never required by an app.
#
#   Road::Build.compile([spinel, ..., "-o", tmp], tmp, out, 180)  # => Road::Build::Result
#
# The compiler runs in its own process group. When the budget runs out, when it fails, or
# when road-build itself is interrupted (Ctrl-C, SIGTERM), the whole group is killed and
# reaped, the partial file is removed and the previous output is left as it was.
require "fileutils"

class Road
  module Build
    # Seconds a native app build may take by default. A first build of a mid-sized app
    # took 30 to 60 s on two vCPUs (a larger app exceeded the old 30 s budget there);
    # bin/probe keeps its own 30 s per probe, and the server's limits are separate.
    DEFAULT_TIMEOUT = 180

    Result = Struct.new(:outcome, :seconds, :exit_status) do
      def ok? = outcome == :ok
    end

    # A budget from the command line or ROAD_BUILD_TIMEOUT: a whole number of seconds, at least 1.
    def self.timeout_value(text, source: "--timeout")
      raise ArgumentError, "#{source} needs a whole number of seconds, at least 1 (got #{text.inspect})" unless text.to_s.match?(/\A[1-9]\d{0,6}\z/)

      text.to_i
    end

    # Default compile budget: ROAD_BUILD_TIMEOUT when set and non-empty, else DEFAULT_TIMEOUT.
    def self.default_timeout(env = ENV)
      raw = env["ROAD_BUILD_TIMEOUT"]
      return DEFAULT_TIMEOUT if raw.nil? || raw.empty?

      timeout_value(raw, source: "ROAD_BUILD_TIMEOUT")
    end

    # Where an app's own files are looked for: the entry file's directory, then the project
    # root (the nearest directory up from there with a Gemfile), when there is another one.
    def self.app_dirs(dir)
      dir = File.expand_path(dir)
      root = dir
      root = File.dirname(root) until File.file?(File.join(root, "Gemfile")) || root == File.dirname(root)
      File.file?(File.join(root, "Gemfile")) ? [dir, root].uniq : [dir]
    end

    # The gem's sig/ directory when it holds at least one .rbs file, else nil.
    def self.gem_rbs_dir(gem_root)
      dir = File.expand_path(File.join(gem_root.to_s, "sig"))
      return nil unless File.directory?(dir)

      Dir.glob(File.join(dir, "**", "*.rbs")).empty? ? nil : dir
    end

    # "--rbs DIR" pairs for dirs not already named as --rbs in existing_words (from
    # spin flags or user compiler flags after --).
    def self.rbs_flags(dirs, existing_words = [])
      seen = {}
      i = 0
      while i < existing_words.length
        word = existing_words[i]
        if word == "--rbs" && i + 1 < existing_words.length
          record_rbs_path(seen, existing_words[i + 1])
          i += 2
          next
        elsif word.start_with?("--rbs=")
          record_rbs_path(seen, word.delete_prefix("--rbs="))
        end
        i += 1
      end
      flags = []
      dirs.each do |dir|
        next if dir.nil? || dir.empty?

        key = canonical_rbs_path(dir)
        next if seen[key]

        seen[key] = true
        flags << "--rbs" << dir
      end
      flags
    end

    def self.record_rbs_path(seen, dir)
      seen[canonical_rbs_path(dir)] = true unless dir.nil? || dir.empty?
    end
    private_class_method :record_rbs_path

    def self.canonical_rbs_path(dir)
      expanded = File.expand_path(dir)
      File.exist?(expanded) ? File.realpath(expanded) : expanded
    rescue SystemCallError
      File.expand_path(dir)
    end
    private_class_method :canonical_rbs_path

    def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Runs command, which writes tmp; renames tmp to out when it exits 0 in time.
    # :ok, :timeout or :failed (with the exit status); out changes only on :ok.
    def self.compile(command, tmp, out, timeout)
      result = compile_staged(command, tmp, timeout)
      return result unless result.ok?

      commit_pair(bin_tmp: tmp, bin_out: out)
      result
    end

    # Runs command to write tmp without swapping it into place yet, so callers that
    # also stage companion outputs (such as frontend assets) can commit or roll back
    # the whole release together. On failure, timeout or interrupt, tmp is removed.
    # options go to Process.spawn.
    def self.compile_staged(command, tmp, timeout, **options)
      File.delete(tmp) if File.exist?(tmp)
      ready = false
      begin
        result = run_group(command, timeout, **options)
        return result unless result.ok?
        return Result.new(:failed, result.seconds, result.exit_status) unless File.file?(tmp)

        ready = true
        result
      ensure
        File.delete(tmp) if !ready && File.file?(tmp)
      end
    end

    # Runs command in its own process group within timeout seconds: :ok, :timeout or
    # :failed. Unless it succeeds, the whole group is killed, also on an interrupt.
    def self.run_group(command, timeout, **options)
      start = now
      # Defer signals through spawn and cleanup so interruption cannot strand the group.
      Thread.handle_interrupt(SignalException => :never) do
        pid = Process.spawn(*command, pgroup: true, **options)
        status = nil
        begin
          Thread.handle_interrupt(SignalException => :immediate) do
            deadline = start + timeout
            while status.nil? && now < deadline
              _, status = Process.wait2(pid, Process::WNOHANG)
              sleep 0.05 unless status
            end
          end
          seconds = (now - start).round(1)
          return Result.new(:timeout, seconds, nil) if status.nil?

          Result.new(status.success? ? :ok : :failed, seconds, status.exitstatus)
        ensure
          # A failed command can leave a child running even after we reaped its leader.
          stop_group(pid) unless status&.success?
        end
      end
    end

    # Swaps a staged binary (and optional staged asset directory) into place.
    # If swapping fails partway through, restores any previous asset directory and
    # removes staged outputs so the previous release remains intact.
    def self.commit_pair(bin_tmp:, bin_out:, assets_tmp: nil, assets_out: nil)
      if assets_tmp.nil? || assets_out.nil?
        File.rename(bin_tmp, bin_out)
        return
      end

      backup = nil
      swapped_assets = false
      begin
        if File.exist?(assets_out)
          backup = File.join(File.dirname(assets_out), ".#{File.basename(assets_out)}.old.#{Process.pid}")
          FileUtils.rm_rf(backup)
          File.rename(assets_out, backup)
        end
        File.rename(assets_tmp, assets_out)
        swapped_assets = true
        File.rename(bin_tmp, bin_out)
        FileUtils.rm_rf(backup) if backup
      rescue Exception # rubocop:disable Lint/RescueException -- roll back staged release on any fault
        if swapped_assets
          begin
            FileUtils.rm_rf(assets_out)
          rescue StandardError
            nil
          end
          File.rename(backup, assets_out) if backup && File.exist?(backup)
        elsif backup && File.exist?(backup) && !File.exist?(assets_out)
          begin
            File.rename(backup, assets_out)
          rescue StandardError
            nil
          end
        end
        FileUtils.rm_rf(assets_tmp) if File.exist?(assets_tmp)
        File.delete(bin_tmp) if File.file?(bin_tmp)
        raise
      end
    end

    # Kills the compiler's process group (the C compiler and anything else it started)
    # and reaps the compiler.
    def self.stop_group(pid)
      Process.kill("KILL", -pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    ensure
      begin
        Process.wait(pid)
      rescue Errno::ECHILD
        nil
      end
    end
  end
end
