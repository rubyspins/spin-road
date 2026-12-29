# frozen_string_literal: true

# `road spin-up`: prepares and starts an existing Road app in development.
#
#   1. Checks environment (refuses production) and project layout (Gemfile, entry point,
#      unambiguous database target) before any side effects.
#   2. Checks the app's bundle and runs `bundle install` only when needed (respecting
#      Gemfile.lock), then hands off to the project's bundled Road version and compiler
#      pin without recursive startup or PATH lookups.
#   3. Defaults to CRuby. With `--check-native`, prepares the pinned Spinel compiler via
#      Road::SetupCommand.ensure (honoring explicit SPINEL_ROOT).
#   4. Runs applicable development checks before migrating; missing optional native tools
#      never block CRuby.
#   5. Applies pending development migrations once via Road::DbCommand.migrate (skipping
#      declared database-free apps, never resetting or seeding data).
#   6. Starts Road::DevServer in the foreground, reporting the URL only after readiness
#      and passing interrupts through cleanly with no orphan children.
#
# CRuby only, never required by an app.
require "rbconfig"
require "shellwords"
require "socket"
require_relative "version"
require_relative "toolchain"
require_relative "frontend"
require_relative "setup_command"
require_relative "doctor_command"
require_relative "db_command"
require_relative "dev_server"

class Road
  module SpinUpCommand
    PRODUCTION_ENV_VARS = %w[APP_ENV RACK_ENV ROAD_ENV RAILS_ENV].freeze
    REEXEC_ENV = "ROAD_SPIN_UP_REEXEC"
    REEXEC_DIR_ENV = "ROAD_SPIN_UP_DIR"
    REMOTE_DB_SCHEMES = %w[postgres:// postgresql:// mysql:// mysql2://].freeze

    def self.help(program = "road spin-up")
      <<~TEXT
        #{program} [--dry-run] [--check-native] [--port PORT] [--bind HOST] [--no-reload] [--poll SECONDS]
          Prepares and starts an existing Road app in local development (run in the app's
          directory). Bootstrapping a trusted project may install gems (respecting
          Gemfile.lock), install locked frontend packages for opted-in projects
          (road.frontend.json), and apply pending development migrations. Refuses production
          environments and unsupported or ambiguous layouts before side effects.
          Defaults to CRuby; --check-native also prepares the pinned Spinel compiler via
          road setup (honoring SPINEL_ROOT) and checks native builds in the background.
          Repeat --gem NAME and -I DIR to add search paths to the native build.
          --dry-run shows the plan offline without evaluating app code, writing files,
          opening the database or starting processes.
      TEXT
    end

    def self.run(argv, program = "road spin-up", out: $stdout, err: $stderr, dir: Dir.pwd, env: ENV)
      options = parse_options(argv, program, out, err, env)
      return options if options.is_a?(Integer)

      app_dir = File.expand_path(dir)
      prod_var = production_env_var(env)
      if prod_var
        err.puts "road: spin-up is for local development only (refusing under #{prod_var}=production)"
        return 1
      end

      layout, layout_error = inspect_layout(app_dir, env)
      if layout_error
        err.puts "road: #{layout_error}"
        return 1
      end

      if layout[:frontend] && !Frontend.loopback_host?(options[:host])
        err.puts "road: frontend dev server only binds to loopback addresses (got #{options[:host].inspect}; use 127.0.0.1, localhost or ::1)"
        return 1
      end

      return run_dry(app_dir, layout, options, out:, err:, env:) if options[:dry_run]

      already_reexec = env[REEXEC_ENV] == "1"
      if already_reexec
        expected_dir = env[REEXEC_DIR_ENV].to_s
        # The markers belong to this one handoff. The app server and anything it starts
        # inherit ENV, and a road spin-up there must bootstrap its own project.
        ENV.delete(REEXEC_ENV)
        ENV.delete(REEXEC_DIR_ENV)
        actual_dir = safe_realpath(app_dir)
        if !expected_dir.empty? && expected_dir != actual_dir
          err.puts "road: spin-up aborted to prevent recursive startup across directories"
          return 1
        end
      else
        if layout[:frontend]
          out.puts "spin-up: preparing trusted project in #{app_dir} (may install gems, install locked frontend packages, and apply pending development migrations)"
        else
          out.puts "spin-up: preparing trusted project in #{app_dir} (may install gems and apply pending development migrations)"
        end
        out.flush

        bundle_status = ensure_bundle(app_dir, out:, err:, env:)
        return bundle_status unless bundle_status == 0

        return handoff_to_project_bundle(app_dir, argv, out:, err:, env:) unless in_project_bundle?(app_dir, env)
      end

      run_prepared(app_dir, layout, options, program:, out:, err:, env:)
    end

    def self.parse_options(argv, program, out, err, env)
      dry_run = false
      check_native = false
      native_build_args = []
      host = env.fetch("BIND", "127.0.0.1")
      port = env.fetch("PORT", "4592")
      reload = true
      poll = 0.3
      args = argv.dup

      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print help(program)
          return 0
        when "--dry-run"
          dry_run = true
        when "--check-native"
          check_native = true
        when DevServer::NATIVE_BUILD_OPTION
          option = DevServer.native_build_option(arg, args)
          return usage(program, err, "#{arg} needs a gem name or include directory") unless option

          native_build_args.concat(option)
        when "--no-reload"
          reload = false
        when "-p", "--port"
          port = args.shift
          return usage(program, err, "--port needs a port number") if port.nil?
        when /\A--port=(.*)\z/
          port = Regexp.last_match(1)
        when "-b", "--bind"
          host = args.shift
          return usage(program, err, "--bind needs a host address") if host.nil?
        when /\A--bind=(.*)\z/
          host = Regexp.last_match(1)
        when "--poll"
          poll_str = args.shift
          return usage(program, err, "--poll needs seconds") if poll_str.nil?

          poll = DevServer.parse_poll(poll_str)
          return usage(program, err, "invalid --poll #{poll_str.inspect}") if poll.nil?
        when /\A--poll=(.*)\z/
          poll = DevServer.parse_poll(Regexp.last_match(1))
          return usage(program, err, "invalid --poll #{Regexp.last_match(1).inspect}") if poll.nil?
        else
          return usage(program, err, "unknown argument #{arg.inspect}")
        end
      end

      return usage(program, err, "--gem and -I require --check-native") if !check_native && !native_build_args.empty?

      unless port.to_s.match?(/\A\d+\z/) && (0..65_535).cover?(port.to_i)
        return usage(program, err, "invalid --port #{port.inspect} (expected 0..65535)")
      end

      {
        dry_run:,
        check_native:,
        native_build_args:,
        host:,
        port: port.to_i,
        reload:,
        poll:
      }
    end

    def self.usage(program, err, message)
      err.puts "road: #{message}"
      err.puts "road: usage: #{help(program).lines.first.strip}"
      2
    end

    def self.production_env_var(env)
      PRODUCTION_ENV_VARS.find do |name|
        val = env[name]
        val && val.strip.downcase == "production"
      end
    end

    # Static project inspection: never evaluates app Ruby files, Gemfile, or DB connections.
    def self.inspect_layout(dir, env)
      return [nil, "no such directory: #{dir}"] unless File.directory?(dir)

      gemfile = File.join(dir, "Gemfile")
      return [nil, "no Gemfile in #{dir}: run road spin-up in a Road app directory (or create one with road new NAME)"] unless File.file?(gemfile)

      server_rb = File.join(dir, "server.rb")
      config_ru = File.join(dir, "config.ru")
      entry = if File.file?(server_rb)
                "server.rb"
              elsif File.file?(config_ru)
                "config.ru"
              end
      return [nil, "unsupported layout in #{dir}: expected server.rb or config.ru beside Gemfile"] if entry.nil?

      server_text = File.file?(server_rb) ? File.read(server_rb, encoding: "UTF-8").scrub : ""
      app_rb = File.join(dir, "app.rb")
      app_text = File.file?(app_rb) ? File.read(app_rb, encoding: "UTF-8").scrub : ""
      gemfile_text = File.read(gemfile, encoding: "UTF-8").scrub

      has_migrate_cmd = !server_text.empty? && server_text.match?(DbCommand::MIGRATE)
      has_migrations_index = File.file?(File.join(dir, "db", "migrations.rb"))

      if has_migrations_index && !has_migrate_cmd
        return [nil,
                "ambiguous database layout: db/migrations.rb exists, but server.rb has no migrate command; add cli.command(\"migrate\", ...) to server.rb or remove db/migrations.rb"]
      end

      db_mode = has_migrate_cmd ? :migrate : :none
      uses_sqlite = db_mode == :migrate ||
                    app_text.include?("road/sqlite") || app_text.include?("spinoff/sqlite") ||
                    server_text.include?("road/sqlite") || server_text.include?("spinoff/sqlite") ||
                    gemfile_text.include?("spin-off")

      db_vars = extract_db_env_vars(app_text) | extract_db_env_vars(server_text)
      ambiguous = check_db_ambiguity(db_vars, uses_sqlite:, env:)
      return [nil, ambiguous] if ambiguous

      frontend_spec, fe_error = Frontend.load(dir)
      return [nil, fe_error] if fe_error

      [{
        entry:,
        db_mode:,
        uses_sqlite:,
        db_vars:,
        lockfile: File.file?(File.join(dir, "Gemfile.lock")),
        frontend: frontend_spec
      }, nil]
    end

    # Linear scan for ENV.fetch("FOO_DB" / ENV["FOO_DB" style database env references.
    def self.extract_db_env_vars(text)
      vars = []
      return vars if text.empty?

      pos = 0
      while (idx = text.index("_DB", pos))
        start = idx
        while start > 0
          ch = text.getbyte(start - 1)
          break unless (ch >= 65 && ch <= 90) || (ch >= 48 && ch <= 57) || ch == 95

          start -= 1
        end
        after = text.getbyte(idx + 3)
        before = start > 0 ? text.getbyte(start - 1) : nil
        if (before == 34 || before == 39) && after == before && idx > start
          name = text[start, (idx + 3) - start]
          vars << name unless vars.include?(name)
        end
        pos = idx + 3
      end
      vars
    end

    def self.check_db_ambiguity(db_vars, uses_sqlite:, env:)
      set_db_vars = db_vars.select { |v| env[v] && !env[v].strip.empty? }
      db_url = env["DATABASE_URL"]
      has_db_url = db_url && !db_url.strip.empty?

      if set_db_vars.length > 1
        return "ambiguous database target: multiple database variables are set (#{set_db_vars.join(", ")}); unset extras and retry"
      end

      return "ambiguous database target: both #{set_db_vars.first} and DATABASE_URL are set; unset one and retry" if has_db_url && !set_db_vars.empty?

      if has_db_url && uses_sqlite && REMOTE_DB_SCHEMES.any? { |s| db_url.strip.downcase.start_with?(s) }
        return "ambiguous database target: DATABASE_URL points to a non-SQLite database while this app uses SQLite; unset DATABASE_URL and retry"
      end

      set_db_vars.each do |var|
        val = env[var].strip
        return "ambiguous database target: #{var} points to a directory, not a database file" if File.directory?(val)
      end

      nil
    end

    def self.run_dry(dir, layout, options, out:, err:, env:)
      mode = options[:check_native] ? "CRuby + --check-native" : "CRuby"
      fe = layout[:frontend]
      out.puts "spin-up: dry run (offline, writes nothing, starts no processes)"
      if fe
        out.puts "  note:      bootstrapping a trusted project may download gems, install locked frontend packages, and apply pending development migrations"
      else
        out.puts "  note:      bootstrapping a trusted project may download gems and apply pending development migrations"
      end
      out.puts "  directory: #{dir}"
      out.puts "  mode:      #{mode}"
      out.puts "  entry:     #{layout[:entry]}"
      if layout[:lockfile]
        out.puts "  bundle:    Gemfile.lock present (would check bundle and run bundle install only if needed)"
      else
        out.puts "  bundle:    no Gemfile.lock (would run bundle install)"
      end
      if fe
        fe_state = if fe.installed?
                     "installed and matches #{fe.lockfile} (would skip install for warm offline restart)"
                   elsif fe.lockfile_present?
                     "#{fe.lockfile} present (would run #{fe.prepare_command.join(" ")})"
                   else
                     "missing #{fe.lockfile} (would fail: locked dependencies are required)"
                   end
        out.puts "  frontend:  #{fe.dir}/ (#{fe.package_manager}, #{fe_state})"
      end

      if options[:check_native]
        setup_status, = SetupCommand.ensure(dry_run: true, out:, err:, env:)
        return setup_status unless setup_status == 0
      end

      native_build_args = options[:native_build_args]
      out.puts "  build:     would pass #{Shellwords.join(native_build_args)} to road-build" unless native_build_args.empty?
      out.puts "  checks:    would verify #{mode} development prerequisites"
      if layout[:db_mode] == :migrate
        out.puts "  migrate:   would run road db migrate (pending migrations only; existing data preserved)"
      else
        out.puts "  migrate:   skipped (no database migrations declared)"
      end
      port_label = options[:port] == 0 ? "ephemeral" : options[:port].to_s
      reload_label = options[:reload] ? "with reload" : "without reload"
      if fe
        out.puts "  server:    would start Road and #{fe.dir}/ dev server on http://#{options[:host]}:#{port_label} (#{reload_label})"
      else
        out.puts "  server:    would start road server on http://#{options[:host]}:#{port_label} (#{reload_label})"
      end
      0
    end

    def self.project_bundle_env(dir, env) = DevServer.project_bundle_env(dir, env)

    def self.in_project_bundle?(dir, env)
      return false unless defined?(Bundler)

      current = env["BUNDLE_GEMFILE"]
      return false if current.nil? || current.empty?
      return false unless File.file?(current)

      safe_realpath(current) == safe_realpath(File.join(dir, "Gemfile"))
    end

    def self.ensure_bundle(dir, out:, err:, env:)
      bundle_cmd = Toolchain.on_path("bundle", env:)
      unless bundle_cmd
        err.puts "road: spin-up failed at step 'bundle check' (bundle not found on PATH); install Bundler and retry"
        return 1
      end

      child_env = project_bundle_env(dir, env)
      lockfile = File.join(dir, "Gemfile.lock")

      if File.file?(lockfile)
        ok, = run_child([bundle_cmd, "check"], chdir: dir, env: child_env, stream: false)
        if ok
          out.puts "spin-up: bundle up to date"
          out.flush
          return 0
        end
      end

      out.puts "spin-up: installing gems (bundle install)"
      out.flush
      local_status, = run_child_status([bundle_cmd, "install", "--local"], chdir: dir, env: child_env, stream: false)
      return 0 if local_status == 0

      status, output = run_child_status([bundle_cmd, "install", "--prefer-local"], chdir: dir, env: child_env, stream: false)
      return 0 if status == 0

      err.puts "road: spin-up failed at step 'bundle install' (exit #{status})"
      output.to_s.lines.last(10).each { |line| err.puts "  #{line.rstrip}" unless line.strip.empty? }
      err.puts "road: retry with: bundle install"
      status
    end

    def self.handoff_to_project_bundle(dir, original_argv, out:, err:, env:)
      child_env = project_bundle_env(dir, env).merge(
        REEXEC_ENV => "1",
        REEXEC_DIR_ENV => safe_realpath(dir)
      )
      loader = <<~RUBY
        begin
          path = Gem.bin_path("spin-road", "road")
        rescue Gem::Exception
          $stderr.puts "road: spin-up failed: spin-road is not in this project's bundle; add gem \\"spin-road\\" to Gemfile and retry"
          exit 1
        end
        load path
      RUBY
      cmd = [RbConfig.ruby, "-rbundler/setup", "-e", loader, "--", "spin-up", *original_argv]
      status, = run_child_status(cmd, chdir: dir, env: child_env, stream: true, out:, err:)
      status
    end

    def self.run_prepared(dir, layout, options, program:, out:, err:, env:)
      effective_env = env.to_h

      if options[:check_native]
        setup_status, resolution = SetupCommand.ensure(dry_run: false, out:, err:, env: effective_env)
        unless setup_status == 0
          err.puts "road: spin-up failed at step 'road setup' (exit #{setup_status}); retry with: bundle exec road setup"
          return setup_status
        end
        effective_env["SPINEL_ROOT"] = resolution.root if resolution&.ok? && resolution.root
      end

      unless provided_checks_pass?(dir, effective_env, options[:check_native], err)
        err.puts "road: spin-up failed at step 'road doctor' (exit 1); retry with: bundle exec road doctor"
        return 1
      end

      check_status = check_prerequisites(
        check_native: options[:check_native],
        layout:,
        out:,
        err:,
        env: effective_env
      )
      unless check_status == 0
        err.puts "road: spin-up failed at step 'road doctor' (exit #{check_status}); retry with: bundle exec road doctor"
        return check_status
      end

      if layout[:frontend]
        fe_status = Frontend.prepare(layout[:frontend], out:, err:, env: effective_env)
        return fe_status unless fe_status == 0
      end

      if layout[:db_mode] == :migrate
        migrate_status = DbCommand.migrate(dir, err)
        unless migrate_status == 0
          err.puts "road: spin-up failed at step 'road db migrate' (exit #{migrate_status}); retry with: bundle exec road db migrate"
          return migrate_status
        end
      else
        out.puts "spin-up: migrate skipped (no database migrations declared)"
        out.flush
      end

      if options[:port] != 0
        port_err = check_port_available(options[:host], options[:port])
        if port_err
          err.puts "road: #{port_err}; retry with: #{program} --port PORT"
          return 1
        end
      end

      out.puts "spin-up: native compiler ready (Spinel #{Road::SPINEL[0, 12]})" if options[:check_native]
      out.flush

      prev_spinel = ENV["SPINEL_ROOT"]
      ENV["SPINEL_ROOT"] = effective_env["SPINEL_ROOT"] if options[:check_native] && effective_env["SPINEL_ROOT"]
      begin
        server_opts = {
          dir:,
          entry: layout[:entry],
          host: options[:host],
          port: options[:port],
          reload: options[:reload],
          poll: options[:poll],
          out:,
          err:,
          program:,
          frontend: layout[:frontend],
          check_native: options[:check_native],
          native_build_args: options[:native_build_args]
        }
        DevServer.new(**server_opts).run
      rescue ArgumentError => e
        err.puts "road: #{e.message}"
        1
      ensure
        if options[:check_native]
          if prev_spinel.nil?
            ENV.delete("SPINEL_ROOT")
          else
            ENV["SPINEL_ROOT"] = prev_spinel
          end
        end
      end
    end

    def self.check_prerequisites(check_native:, layout:, out:, err:, env:)
      missing = []
      missing << "Ruby #{RUBY_VERSION} (Road needs 3.4 or later)" unless Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.4")
      missing << "spin-off gem not in bundle (needed for Road::SQLite and migrations)" if layout[:uses_sqlite] && gem_version("spin-off").nil?
      if layout[:entry] == "config.ru"
        missing << "rack gem not in bundle (needed to serve config.ru)" if gem_version("rack").nil?
        missing << "puma gem not in bundle (needed to serve config.ru)" if gem_version("puma").nil?
      end

      missing.concat(Frontend.check_prerequisites(layout[:frontend], env:, require_installed: false)) if layout[:frontend]

      if check_native
        tc = Toolchain.resolve(env:)
        missing << "Spinel (#{tc.detail})" unless tc.ok?
        cc = %w[cc clang gcc].find { |tool| Toolchain.on_path(tool, env:) }
        missing << "C compiler (none of cc, clang, gcc on PATH)" unless cc
        missing << "git not on PATH" unless Toolchain.on_path("git", env:)
        missing << "libsqlite3 not found" if layout[:uses_sqlite] && sqlite_library.nil?
      end

      if missing.empty?
        mode = check_native ? "CRuby + native" : "CRuby"
        out.puts "spin-up: checks pass (#{mode}, road #{Road::VERSION})"
        out.flush
        return 0
      end

      missing.each { |item| err.puts "road: missing #{item}" }
      1
    end

    # What the optional spin-doctor gem finds beyond the checks made here. Warnings don't stop the app.
    def self.provided_checks_pass?(dir, env, check_native, err)
      made = %w[project.kind bundle.gems spinel.compiler tools.cc]
      found = DoctorCommand.provided(dir, env, skip: made, runtime: check_native ? :native : :ruby)
      found.reject { |check| check.status == :pass }.each do |check|
        err.puts "road: #{check.status}: #{check.title}: #{[check.evidence, check.remedy].compact.join(". ")}"
      end
      found.none? { |check| check.status == :failure }
    end

    def self.check_port_available(host, port)
      server = TCPServer.new(host, port)
      server.close
      nil
    rescue Errno::EADDRINUSE
      "port #{port} on #{host} is already in use"
    rescue SocketError, SystemCallError => e
      "cannot bind #{host}:#{port} (#{e.message})"
    end

    def self.gem_version(name)
      Gem::Specification.find_by_name(name).version.to_s
    rescue Gem::MissingSpecError
      nil
    end

    def self.sqlite_library
      found = %w[/opt/homebrew/opt/sqlite/lib/libsqlite3.dylib /usr/local/opt/sqlite/lib/libsqlite3.dylib
                 /usr/lib/x86_64-linux-gnu/libsqlite3.so.0 /usr/lib/aarch64-linux-gnu/libsqlite3.so.0
                 /usr/lib64/libsqlite3.so.0 /usr/lib/libsqlite3.so.0].find { |path| File.exist?(path) }
      return found if found

      RbConfig::CONFIG["host_os"].include?("darwin") ? "the system libsqlite3" : nil
    end

    def self.safe_realpath(path)
      File.realpath(path)
    rescue SystemCallError
      File.expand_path(path)
    end

    def self.run_child(cmd, chdir:, env:, stream: false, out: $stdout, err: $stderr)
      status, output = run_child_status(cmd, chdir:, env:, stream:, out:, err:)
      [status == 0, output]
    end

    # Runs cmd in its own process group so SIGINT/SIGTERM cleans up the entire child tree.
    def self.run_child_status(cmd, chdir:, env:, stream: false, out: $stdout, err: $stderr)
      if stream
        out_has_fd = out.respond_to?(:fileno) && out.fileno
        err_has_fd = err.respond_to?(:fileno) && err.fileno
        if out_has_fd && err_has_fd
          pid = Process.spawn(env, *cmd, chdir:, pgroup: true, out:, err:, unsetenv_others: true)
          wait_child_group(pid)
          return [$?.exitstatus || (128 + $?.termsig.to_i), ""]
        end

        out_r, out_w = IO.pipe
        err_r, err_w = IO.pipe
        pid = Process.spawn(env, *cmd, chdir:, pgroup: true, in: File::NULL, out: out_w, err: err_w, unsetenv_others: true)
        out_w.close
        err_w.close
        t_out = Thread.new { copy_stream(out_r, out) }
        t_err = Thread.new { copy_stream(err_r, err) }
        begin
          wait_child_group(pid)
          t_out.join
          t_err.join
          return [$?.exitstatus || (128 + $?.termsig.to_i), ""]
        rescue Exception # rubocop:disable Lint/RescueException -- terminate child process group on Interrupt/SIGTERM
          kill_group(pid)
          begin
            Process.waitpid(pid)
          rescue StandardError
            nil
          end
          t_out.join(2)
          t_err.join(2)
          raise
        ensure
          out_w.close unless out_w.closed?
          err_w.close unless err_w.closed?
          out_r.close unless out_r.closed?
          err_r.close unless err_r.closed?
        end
      end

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
        wait_child_group(pid)
        reader.join
        [$?.exitstatus || (128 + $?.termsig.to_i), output]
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
      [1, e.message]
    ensure
      w.close if w && !w.closed?
      r.close if r && !r.closed?
    end

    def self.wait_child_group(pid)
      prev_int = Signal.trap("INT") do
        Process.kill("-INT", pid)
      rescue StandardError
        nil
      end
      prev_term = Signal.trap("TERM") do
        Process.kill("-TERM", pid)
      rescue StandardError
        nil
      end
      begin
        Process.wait(pid)
      rescue Interrupt
        begin
          Process.kill("-INT", pid)
        rescue StandardError
          nil
        end
        begin
          Process.wait(pid)
        rescue StandardError
          nil
        end
        raise
      ensure
        Signal.trap("INT", prev_int) if prev_int
        Signal.trap("TERM", prev_term) if prev_term
      end
    end

    def self.copy_stream(src, dst)
      while (chunk = src.readpartial(4096))
        dst.write(chunk)
        dst.flush if dst.respond_to?(:flush)
      end
    rescue EOFError, IOError
      nil
    ensure
      src.close unless src.closed?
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
  end
end
