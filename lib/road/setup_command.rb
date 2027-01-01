# `road setup [--dry-run]`: installs the pinned Spinel compiler into Road's user cache
# (${XDG_CACHE_HOME:-~/.cache}/spin-road/spinel/<platform>-<arch>-<revision>).
#
# Always fetches from Road::SPINEL_REPO and verifies HEAD == Road::SPINEL before running
# any build step. Never reads an installer URL from the app, never modifies PATH or shell
# profiles, and preserves explicit SPINEL_ROOT precedence (failing visibly on mismatch
# without modifying that checkout). Concurrent invocations serialize on a cache lock.
#
# CRuby only, never required by an app. `road spin-up --check-native` shares
# `Road::SetupCommand.ensure`.
require "etc"
require "fileutils"
require "securerandom"
require "tmpdir"
require_relative "version"
require_relative "toolchain"

class Road
  module SetupCommand
    SMOKE_PROGRAM = "puts \"road-setup-smoke\"\n"
    SMOKE_EXPECTED = "road-setup-smoke\n"
    # Git never gives up on a silent connection by itself. Under 1000 bytes a second for
    # 60 seconds, a download fails instead; the same variables in the caller's environment win.
    GIT_ENV = { "GIT_HTTP_LOW_SPEED_LIMIT" => "1000", "GIT_HTTP_LOW_SPEED_TIME" => "60" }.freeze

    def self.help(program = "road setup")
      <<~TEXT
        #{program} [--dry-run]
          Installs the pinned Spinel compiler (#{Road::SPINEL[0, 12]}) from #{Road::SPINEL_REPO}
          into the user cache (${XDG_CACHE_HOME:-~/.cache}/spin-road/spinel/<platform>-<arch>-<rev>),
          verifies the checked-out commit before building, smoke-compiles a tiny program, and
          publishes atomically. Leaves PATH and shell files untouched. If SPINEL_ROOT is set,
          it takes precedence (a mismatched SPINEL_ROOT fails without modifying that checkout).
          --dry-run works offline, checks tools and prints the plan without writing anything.
      TEXT
    end

    def self.run(argv, program = "road setup", out: $stdout, err: $stderr, env: ENV)
      dry_run = false
      args = argv.dup
      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print help(program)
          return 0
        when "--dry-run"
          dry_run = true
        else
          err.puts "road: unknown argument #{arg.inspect}"
          err.puts "road: usage: #{help(program).lines.first.strip}"
          return 2
        end
      end

      status, = self.ensure(dry_run:, out:, err:, env:)
      status
    end

    # Prepares the pinned compiler if not already available. Shared by `road setup` and
    # `road spin-up --check-native`. Returns [exit_status, Road::Toolchain::Resolution].
    def self.ensure(dry_run: false, out: $stdout, err: $stderr, env: ENV,
                    revision: Road::SPINEL, repo: Road::SPINEL_REPO)
      pin = revision[0, 12]
      res = Toolchain.resolve(env:, revision:)

      if res.source == :env
        if res.ok?
          out.puts "setup: using #{res.detail} (nothing to install)"
          return [0, res]
        end
        err.puts "road: #{res.detail}"
        err.puts "road: unset SPINEL_ROOT to install into the managed cache, or update and rebuild that checkout"
        return [1, res]
      end

      if res.source == :cache && res.ok?
        out.puts "setup: Spinel #{pin} already installed (#{res.detail})"
        add_openssl(res.root, out:, env:) unless dry_run || Toolchain.openssl?(res.root)
        return [0, res]
      end

      tools = Toolchain.check_build_tools(env:)
      unless tools[:missing].empty?
        err.puts "road: missing build tools for road setup: #{tools[:missing].join("; ")}"
        return [1, res]
      end

      target = Toolchain.cache_dir(revision, env:)
      jobs = build_jobs
      if dry_run
        out.puts "setup: dry run (offline, writes nothing)"
        out.puts "  repository: #{repo}"
        out.puts "  revision:   #{revision}"
        out.puts "  cache:      #{target}"
        out.puts "  steps:      clone, checkout #{pin}, verify HEAD, make deps, make -j#{jobs}, smoke compile, atomic publish"
        return [0, res]
      end

      install(repo:, revision:, target:, jobs:, out:, err:, env:)
    end

    # The compiler for a native command (road build, road test): the resolved one, or on a
    # cache miss the pinned one installed now, exactly as road setup would. An explicit
    # SPINEL_ROOT is never replaced by a download. offline (or ROAD_OFFLINE=1) keeps the
    # cache miss. Progress goes to err so the command's own output stays clean.
    def self.ensure_for_native(err: $stderr, env: ENV, offline: false, revision: Road::SPINEL, repo: Road::SPINEL_REPO)
      res = Toolchain.resolve(env:, revision:)
      return res if res.ok? || res.source == :env
      return res if offline || env["ROAD_OFFLINE"] == "1"

      err.puts "road: Spinel #{revision[0, 12]} is not installed; installing it now from " \
               "#{repo} (once per machine, usually a few minutes; --offline or ROAD_OFFLINE=1 skips this)"
      _, res = self.ensure(out: err, err:, env:, revision:, repo:)
      res
    end

    def self.install(repo:, revision:, target:, jobs:, out:, err:, env:)
      pin = revision[0, 12]
      cache_root = File.dirname(target)
      key = File.basename(target)
      FileUtils.mkdir_p(cache_root)
      lock_path = File.join(cache_root, "#{key}.lock")

      File.open(lock_path, "a") do |lock|
        lock.flock(File::LOCK_EX)

        # Another invocation may have finished installing while we waited for the lock.
        after_lock = Toolchain.resolve(env:, revision:)
        if after_lock.ok?
          out.puts "setup: Spinel #{pin} already installed (#{after_lock.detail})"
          return [0, after_lock]
        end

        staging = File.join(cache_root, ".staging-#{key}-#{Process.pid}-#{SecureRandom.hex(4)}")
        begin
          child_env = self.child_env(env)

          out.puts "setup: fetching Spinel #{pin} from #{repo}"
          ok, output = run_step(["git", "clone", "--no-checkout", "--filter=blob:none", repo, staging],
            chdir: cache_root, env: child_env)
          return fail_step(err, "git clone failed", output, env:, revision:) unless ok

          ok, output = checkout_revision(staging, revision, child_env)
          return fail_step(err, "failed to checkout revision #{pin}", output, env:, revision:) unless ok

          # Verify the exact pinned commit BEFORE executing any Makefile / build step.
          actual = Toolchain.read_command(["git", "-C", staging, "rev-parse", "HEAD"])
          unless actual == revision
            err.puts "road: setup refused: fetched commit #{actual.inspect} does not match pinned #{revision}; aborting before build"
            return [1, Toolchain.resolve(env:, revision:)]
          end

          out.puts "setup: building Spinel #{pin} (-j#{jobs})"
          ok, output = run_step(%w[make deps], chdir: staging, env: child_env)
          return fail_step(err, "make deps failed", output, env:, revision:) unless ok

          ok, output = run_step(["make", "-j#{jobs}"], chdir: staging, env: child_env)
          return fail_step(err, "make failed", output, env:, revision:) unless ok

          status, _, binary = Toolchain.inspect_checkout(staging, revision)
          unless status == :ok && binary
            err.puts "road: setup failed: built bin/spinel does not match pinned revision #{pin}"
            return [1, Toolchain.resolve(env:, revision:)]
          end

          ok, output = smoke_compile(binary, child_env)
          return fail_step(err, "smoke compile failed", output, env:, revision:) unless ok

          publish_atomically(staging, target)
          final = Toolchain.resolve(env:, revision:)
          out.puts "setup: installed Spinel #{pin} (#{final.detail})"
          note_openssl(target, out)
          [0, final]
        rescue Interrupt, SignalException => e
          err.puts "road: setup interrupted (#{e.class}); staging cleaned up"
          raise
        ensure
          FileUtils.rm_rf(staging) if staging && File.exist?(staging)
        end
      end
    end

    # Builds the openssl package that an earlier setup left out, if the headers are there by now.
    def self.add_openssl(root, out:, env:)
      File.open("#{root}.lock", "a") do |lock|
        lock.flock(File::LOCK_EX)
        next if Toolchain.openssl?(root)

        FileUtils.rm_f(File.join(root, "build", ".probe.mk")) # where its Makefile remembers that there were none
        run_step(["make", "-j#{build_jobs}"], chdir: root, env: child_env(env))
      end
      Toolchain.openssl?(root) ? out.puts("setup: added OpenSSL to it") : note_openssl(root, out)
    end

    def self.note_openssl(root, out)
      out.puts "setup: #{Toolchain::NO_OPENSSL}. #{Toolchain::OPENSSL_REMEDY}" unless Toolchain.openssl?(root)
    end

    def self.child_env(env) = GIT_ENV.merge(env.to_h, "GIT_TERMINAL_PROMPT" => "0")

    def self.checkout_revision(staging, revision, env)
      ok, out = run_step(["git", "-C", staging, "checkout", "--detach", revision], chdir: staging, env:)
      return [true, out] if ok

      ok, fetch_out = run_step(["git", "-C", staging, "fetch", "--depth=1", "origin", revision], chdir: staging, env:)
      return [false, "#{out}\n#{fetch_out}".strip] unless ok

      run_step(["git", "-C", staging, "checkout", "--detach", "FETCH_HEAD"], chdir: staging, env:)
    end

    def self.smoke_compile(binary, env)
      Dir.mktmpdir("road-setup-smoke") do |dir|
        src = File.join(dir, "smoke.rb")
        out_bin = File.join(dir, "smoke")
        File.write(src, SMOKE_PROGRAM)
        ok, compile_out = run_step([binary, "--strict-require", src, "-o", out_bin], chdir: dir, env:)
        return [false, compile_out] unless ok
        return [false, "smoke binary was not created"] unless File.executable?(out_bin)

        ok, run_out = run_step([out_bin], chdir: dir, env:)
        return [false, run_out] unless ok
        return [false, "unexpected smoke output: #{run_out.inspect}"] unless run_out == SMOKE_EXPECTED

        [true, run_out]
      end
    end

    def self.publish_atomically(staging, target)
      if File.exist?(target)
        backup = "#{target}.old-#{Process.pid}-#{SecureRandom.hex(4)}"
        File.rename(target, backup)
        begin
          File.rename(staging, target)
        rescue StandardError
          File.rename(backup, target) if File.exist?(backup) && !File.exist?(target)
          raise
        end
        FileUtils.rm_rf(backup)
      else
        File.rename(staging, target)
      end
    end

    # Runs cmd in its own process group so Interrupt/SIGTERM terminates the entire
    # build tree (git/make/cc) cleanly with no orphan processes.
    def self.run_step(cmd, chdir:, env:)
      r, w = IO.pipe
      pid = Process.spawn(env, *cmd, chdir:, pgroup: true, in: File::NULL, out: w, err: w, unsetenv_others: true)
      w.close
      output = +""
      reader = Thread.new do
        output << r.read.to_s
      ensure
        r.close
      end
      begin
        _, status = Process.wait2(pid)
        reader.join
        [status.success?, output]
      rescue Exception # rubocop:disable Lint/RescueException -- terminate child process group on Interrupt/SIGTERM
        kill_group(pid)
        begin
          Process.waitpid(pid)
        rescue StandardError
          nil
        end
        reader.join(2)
        raise
      end
    rescue SystemCallError => e
      [false, e.message]
    ensure
      w.close if w && !w.closed?
      r.close if r && !r.closed?
    end

    def self.kill_group(pid)
      Process.kill("-TERM", pid)
      10.times do
        return if Process.waitpid(pid, Process::WNOHANG)

        sleep 0.05
      end
      Process.kill("-KILL", pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    def self.fail_step(err, summary, output, env: ENV, revision: Road::SPINEL)
      err.puts "road: setup failed: #{summary}"
      tail = output.to_s.lines.last(8).map(&:rstrip).reject(&:empty?)
      tail.each { |line| err.puts "  #{line}" }
      [1, Toolchain.resolve(env:, revision:)]
    end

    def self.build_jobs
      n = Etc.nprocessors.to_i
      n < 1 ? 1 : [n, 8].min
    rescue StandardError
      2
    end
  end
end
