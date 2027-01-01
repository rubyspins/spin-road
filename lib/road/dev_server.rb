# Foreground development server with file-change reload on CRuby (`road server`),
# exposing its lifecycle cleanly for `road spin-up`. Keeps dependency installation
# and migrations outside `road server`, reports the listening URL only after TCP
# readiness, keeps the last working version running on a syntax error, and cleans up
# its child process group on SIGINT/SIGTERM. CRuby only.
require "rbconfig"
require "socket"
require "stringio"
require_relative "frozen_literals"
require_relative "views_command"
require_relative "i18n_command"
require_relative "frontend"

class Road
  class DevServer
    SKIP_DIRS = %w[.git build tmp vendor node_modules .bundle].freeze
    WATCH_EXTS = [".rb", *Road::Template::EXTENSIONS, ".json"].freeze
    READY_TIMEOUT = 10.0
    FRONTEND_READY_TIMEOUT = 20.0
    STOP_TIMEOUT = 3.0
    NATIVE_BUILD_OPTION = /\A(?:--gem(?:=.*)?|-I.*)\z/

    def self.help(program = "road server")
      <<~TEXT
        #{program} [ENTRY] [--port PORT] [--bind HOST] [--no-reload] [--poll SECONDS] [--check-native]
          Starts an already prepared Road app in the foreground on CRuby (default ENTRY:
          server.rb, else config.ru). Reports the listening URL only after the server accepts
          connections. Restarts on .rb, .json and view changes unless --no-reload is given, and
          keeps the previous working server running when an edited Ruby file has a syntax
          error. For projects opted into a frontend (road.frontend.json), supervises the
          local frontend dev server alongside Road on one loopback URL. Does not install
          gems, install frontend packages, or run migrations. With --check-native, reports
          background builds using an already prepared pinned Spinel. Combine with
          --no-reload to check at startup only. Repeat --gem NAME and -I DIR to add
          search paths to the native build.
      TEXT
    end

    def self.run_cli(argv, program = "road server", out = $stdout, err = $stderr, dir: Dir.pwd)
      host = ENV.fetch("BIND", "127.0.0.1")
      port = ENV.fetch("PORT", "4592")
      reload = true
      check_native = false
      native_build_args = []
      poll = 0.3
      positional = []
      args = argv.dup
      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print help(program)
          return 0
        when "--no-reload" then reload = false
        when "--check-native" then check_native = true
        when NATIVE_BUILD_OPTION
          option = native_build_option(arg, args)
          return usage(program, err, "#{arg} needs a gem name or include directory") unless option

          native_build_args.concat(option)
        when "-p", "--port"
          port = args.shift
          return usage(program, err, "--port needs a port number") if port.nil?
        when /\A--port=(.*)\z/ then port = Regexp.last_match(1)
        when "-b", "--bind"
          host = args.shift
          return usage(program, err, "--bind needs a host address") if host.nil?
        when /\A--bind=(.*)\z/ then host = Regexp.last_match(1)
        when "--poll"
          poll_str = args.shift
          return usage(program, err, "--poll needs seconds") if poll_str.nil?

          poll = parse_poll(poll_str)
          return usage(program, err, "invalid --poll #{poll_str.inspect}") if poll.nil?
        when /\A--poll=(.*)\z/
          poll = parse_poll(Regexp.last_match(1))
          return usage(program, err, "invalid --poll #{Regexp.last_match(1).inspect}") if poll.nil?
        when /\A-/ then return usage(program, err, "unknown option #{arg}")
        else positional << arg
        end
      end
      return usage(program, err, "--gem and -I require --check-native") if !check_native && !native_build_args.empty?
      return usage(program, err, "expected at most one ENTRY path") if positional.length > 1
      unless port.to_s.match?(/\A\d+\z/) && (0..65_535).cover?(port.to_i)
        return usage(program, err, "invalid --port #{port.inspect} (expected 0..65535)")
      end

      begin
        server = new(dir:, entry: positional.first, host:, port: port.to_i,
          reload:, poll:, out:, err:, program:, check_native:, native_build_args:)
      rescue ArgumentError => e
        err.puts "#{program}: #{e.message}"
        return 1
      end
      server.run
    end

    def self.native_build_option(arg, args)
      flag = arg.start_with?("--gem") ? "--gem" : "-I"
      value = if arg == flag
                args.shift
              else
                attached = arg.delete_prefix(flag)
                flag == "--gem" ? attached.delete_prefix("=") : attached
              end
      return if value.nil? || value.empty? || (arg == flag && value.start_with?("-"))

      [flag, value]
    end

    def self.parse_poll(str)
      return nil unless str.match?(/\A\d+(?:\.\d+)?\z/)

      val = str.to_f
      val > 0.0 && val <= 60.0 ? val : nil
    end

    def self.usage(program, err, message)
      err.puts "#{program}: #{message}"
      err.print help(program)
      2
    end

    attr_reader :dir, :entry, :host, :port, :url, :backend_url, :frontend

    def initialize(dir: Dir.pwd, entry: nil, host: "127.0.0.1", port: 4592, reload: true,
                   poll: 0.3, out: $stdout, err: $stderr, program: "road server",
                   on_ready: nil, on_change: nil, frontend: :auto, check_native: false, native_build_args: [])
      @dir = File.expand_path(dir)
      @entry = resolve_entry(entry)
      @host = host
      @frontend = resolve_frontend(frontend)
      if @frontend && !Road::Frontend.loopback_host?(@host)
        raise ArgumentError, "frontend dev server only binds to loopback addresses (got #{@host.inspect}; use 127.0.0.1, localhost or ::1)"
      end

      @port = port == 0 ? pick_port(@host) : port
      @url = "http://#{@host}:#{@port}"
      if @frontend
        @backend_host = "127.0.0.1"
        @backend_port = pick_port_distinct(@backend_host, @port)
        @backend_url = "http://#{@backend_host}:#{@backend_port}"
      else
        @backend_host = @host
        @backend_port = @port
        @backend_url = @url
      end
      @reload = reload
      @poll = poll
      @out = out
      @err = err
      @program = program
      @on_ready = on_ready
      @on_change = on_change
      @child_pid = nil
      @frontend_pid = nil
      @stopping = false
      @snapshot = {}
      return unless check_native

      require_relative "native_check"
      env = File.file?(File.join(@dir, "Gemfile")) ? DevServer.project_bundle_env(@dir) : ENV.to_h
      @native_check = NativeCheck.new(dir: @dir, entry: @entry, env:, build_args: native_build_args) do |stream, message|
        io = stream == :err ? err : out
        io.puts "#{program}: #{message}"
        io.flush
      end
    end

    # Runs the server in the foreground until SIGINT/SIGTERM (returns 0) or fatal boot error (1).
    def run
      prev_int = Signal.trap("INT") { @stopping = true }
      prev_term = Signal.trap("TERM") { @stopping = true }
      @snapshot = take_snapshot if @reload || @native_check

      return 1 unless start_checked(initial: true)

      @native_check&.schedule
      pending_changes = []

      until @stopping
        sleep_step(@poll)
        break if @stopping

        if @frontend_pid && reaped?(@frontend_pid)
          @frontend_pid = nil
          @err.puts "#{@program}: frontend server exited"
          @err.flush
          stop_all_children
          return 1
        end

        if @child_pid && reaped?(@child_pid)
          @child_pid = nil
          unless @reload
            @err.puts "#{@program}: server exited"
            @err.flush
            stop_all_children
            return 1
          end
          @err.puts "#{@program}: server exited (waiting for changes)"
          @err.flush
        end

        next unless @reload || @native_check

        current = take_snapshot
        changed = diff_snapshots(@snapshot, current)
        if changed.empty?
          @native_check&.tick
          next
        end

        @snapshot = current
        @native_check&.invalidate
        next unless @reload

        @on_change&.call(changed)
        pending_changes |= changed

        rb_paths = pending_changes.select { |rel| rel.end_with?(".rb") && current.key?(rel) }
        bad = first_syntax_error(rb_paths)
        if bad
          @err.puts "#{@program}: syntax error in #{bad[0]}: #{bad[1]} (keeping previous server running)"
          @err.flush
          next
        end

        err_msg = recompile_assets(pending_changes)
        if err_msg
          @err.puts "#{@program}: #{err_msg} (keeping previous server running)"
          @err.flush
          next
        end

        pending_changes.clear
        @out.puts "#{@program}: reloading (#{changed.join(", ")})"
        @out.flush
        stop_backend
        @native_check&.schedule if start_checked(initial: false)
      end
      0
    ensure
      stop_all_children
      @native_check&.stop
      Signal.trap("INT", prev_int) if prev_int
      Signal.trap("TERM", prev_term) if prev_term
    end

    def stop
      @stopping = true
      stop_all_children
    end

    def child_alive?
      return false if @child_pid.nil?

      !reaped?(@child_pid)
    end

    def frontend_alive?
      return false if @frontend_pid.nil?

      !reaped?(@frontend_pid)
    end

    private

    def resolve_frontend(frontend)
      return nil if frontend.nil? || frontend == false
      return frontend unless frontend == :auto

      spec, fe_err = Road::Frontend.load(@dir)
      raise ArgumentError, fe_err if fe_err

      spec
    end

    def resolve_entry(entry)
      if entry
        full = File.expand_path(entry, @dir)
        raise ArgumentError, "no such entry file #{entry}" unless File.file?(full)

        return entry
      end
      return "server.rb" if File.file?(File.join(@dir, "server.rb"))
      return "config.ru" if File.file?(File.join(@dir, "config.ru"))

      raise ArgumentError, "no server.rb or config.ru in #{@dir} (pass ENTRY)"
    end

    def pick_port(host) = TCPServer.open(host, 0) { |s| s.addr[1] }

    def pick_port_distinct(host, avoid_port)
      10.times do
        candidate = pick_port(host)
        return candidate if candidate != avoid_port
      end
      pick_port(host)
    end

    def start_checked(initial:)
      if initial
        rb_files = take_snapshot.keys.select { |rel| rel.end_with?(".rb") }
        bad = first_syntax_error(rb_files)
        if bad
          @err.puts "#{@program}: syntax error in #{bad[0]}: #{bad[1]}"
          @err.flush
          return false
        end
        if @frontend
          missing = Road::Frontend.check_prerequisites(@frontend, env: ENV, require_installed: true)
          unless missing.empty?
            missing.each { |item| @err.puts "#{@program}: #{item}" }
            @err.flush
            return false
          end
        end
        unless port_free?(@host, @port)
          @err.puts "#{@program}: port #{@port} on #{@host} is already in use"
          @err.flush
          return false
        end
        if @frontend && !port_free?(@backend_host, @backend_port)
          @backend_port = pick_port_distinct(@backend_host, @port)
          @backend_url = "http://#{@backend_host}:#{@backend_port}"
        end
      end

      spawn_child
      unless wait_ready(@backend_host, @backend_port, @child_pid, READY_TIMEOUT)
        stop_all_children
        unless @stopping
          @err.puts "#{@program}: server did not become ready on #{@backend_url}"
          @err.flush
        end
        return false
      end

      if @frontend && @frontend_pid.nil?
        spawn_frontend_child
        unless wait_ready(@host, @port, @frontend_pid, FRONTEND_READY_TIMEOUT, companion_pid: @child_pid)
          stop_all_children
          unless @stopping
            @err.puts "#{@program}: frontend server did not become ready on #{@url}"
            @err.flush
          end
          return false
        end
      end

      @out.puts "listening on #{@url}"
      @out.flush
      @on_ready&.call(@url)
      true
    end

    def port_free?(host = @host, port = @port)
      s = TCPServer.new(host, port)
      s.close
      true
    rescue Errno::EADDRINUSE
      false
    rescue SystemCallError
      true
    end

    def spawn_child
      cmd = child_command
      # The app's own output (request logs, puts) shows in the terminal; a StringIO has no descriptor.
      out = @out.respond_to?(:fileno) && @out.fileno ? @out : File::NULL
      err = @err.respond_to?(:fileno) && @err.fileno ? @err : File::NULL
      gemfile = File.join(@dir, "Gemfile")
      if File.file?(gemfile)
        env = FrozenLiterals.env(DevServer.project_bundle_env(@dir))
        env["BIND"] = @backend_host
        env["PORT"] = @backend_port.to_s
        env["WORKERS"] = "1"
        @child_pid = Process.spawn(env, *cmd, chdir: @dir, out:, err:, pgroup: true, unsetenv_others: true)
      else
        env = { "BIND" => @backend_host, "PORT" => @backend_port.to_s, "WORKERS" => "1" }.merge(FrozenLiterals.env(ENV.to_h.slice("RUBYOPT")))
        @child_pid = Process.spawn(env, *cmd, chdir: @dir, out:, err:, pgroup: true)
      end
    end

    def spawn_frontend_child
      cmd, extra_env = @frontend.dev_command(host: @host, port: @port, backend_url: @backend_url)
      out = @out.respond_to?(:fileno) && @out.fileno ? @out : File::NULL
      err = @err.respond_to?(:fileno) && @err.fileno ? @err : File::NULL
      env = ENV.to_h.reject { |k, _| BUNDLER_KEY.call(k) }
      env.merge!(extra_env)
      @frontend_pid = Process.spawn(env, *cmd, chdir: @frontend.full_dir, in: File::NULL, out:, err:,
        pgroup: true, unsetenv_others: true)
    end

    BUNDLER_KEY = ->(k) { k.start_with?("BUNDLE_", "BUNDLER_") || k == "RUBYOPT" || k == "RUBYLIB" }

    # The environment for a child that runs under dir's own bundle: the current ENV with the
    # variables Bundler set for this process undone (Bundler.unbundled_env). Other
    # variables follow ENV, so one removed from ENV stays removed.
    def self.project_bundle_env(dir, env = ENV)
      merged = env.to_h.reject { |k, _| BUNDLER_KEY.call(k) }
      if defined?(Bundler)
        Bundler.unbundled_env.each { |k, v| merged[k] = v if BUNDLER_KEY.call(k) }
      end
      # Keep an explicit BUNDLE_APP_CONFIG only when it belongs to this project.
      app_cfg = env["BUNDLE_APP_CONFIG"]
      merged["BUNDLE_APP_CONFIG"] = app_cfg if app_cfg && !app_cfg.empty? && safe_realpath(File.dirname(app_cfg)).start_with?(safe_realpath(dir))
      merged["BUNDLE_GEMFILE"] = File.join(dir, "Gemfile")
      merged
    end

    def self.safe_realpath(path)
      File.realpath(path)
    rescue SystemCallError
      File.expand_path(path)
    end

    def child_command
      if @entry.end_with?(".ru")
        base = ["puma", "-t", "1:1", "-b", "tcp://#{@backend_host}:#{@backend_port}", @entry]
        File.file?(File.join(@dir, "Gemfile")) ? ["bundle", "exec", *base] : base
      elsif File.file?(File.join(@dir, "Gemfile"))
        [RbConfig.ruby, "-rbundler/setup", @entry]
      else
        [RbConfig.ruby, @entry]
      end
    end

    def wait_ready(host = @backend_host, port = @backend_port, pid = @child_pid, timeout = READY_TIMEOUT, companion_pid: nil)
      deadline = monotonic + timeout
      while monotonic < deadline && !@stopping
        return false if pid.nil? || reaped?(pid)
        return false if companion_pid && reaped?(companion_pid)

        begin
          TCPSocket.new(host, port).close
          return true
        rescue SystemCallError
          sleep 0.025
        end
      end
      false
    end

    def stop_backend
      stop_group(@child_pid)
      @child_pid = nil
    end

    def stop_all_children
      pids = [@frontend_pid, @child_pid].compact
      @frontend_pid = nil
      @child_pid = nil
      return if pids.empty?

      pids.each do |pid|
        Process.kill("TERM", -pid)
      rescue StandardError
        nil
      end
      deadline = monotonic + STOP_TIMEOUT
      sleep 0.02 until pids.all? { |pid| reaped?(pid) } || monotonic >= deadline
      pids.each do |pid|
        next if reaped?(pid)

        begin
          Process.kill("KILL", -pid)
        rescue StandardError
          nil
        end
        begin
          Process.wait(pid)
        rescue StandardError
          nil
        end
      end
    end

    def stop_group(pid)
      return if pid.nil?

      begin
        Process.kill("TERM", -pid)
      rescue StandardError
        nil
      end
      deadline = monotonic + STOP_TIMEOUT
      sleep 0.02 until reaped?(pid) || monotonic >= deadline
      return if reaped?(pid)

      begin
        Process.kill("KILL", -pid)
      rescue StandardError
        nil
      end
      begin
        Process.wait(pid)
      rescue StandardError
        nil
      end
    end

    def reaped?(pid)
      !Process.wait(pid, Process::WNOHANG).nil?
    rescue Errno::ECHILD
      true
    end

    def sleep_step(seconds)
      deadline = monotonic + seconds
      while !@stopping && (left = deadline - monotonic) > 0
        sleep(left < 0.05 ? left : 0.05)
      end
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def take_snapshot
      snap = {}
      scan_dir(@dir, "", snap)
      snap
    end

    def scan_dir(abs, rel, snap)
      Dir.children(abs).sort.each do |name|
        next if name.start_with?(".")

        child_rel = rel.empty? ? name : "#{rel}/#{name}"
        child_abs = File.join(abs, name)
        if File.directory?(child_abs)
          next if SKIP_DIRS.include?(name)
          next if @frontend && child_rel == @frontend.dir

          scan_dir(child_abs, child_rel, snap)
        elsif WATCH_EXTS.any? { |ext| name.end_with?(ext) }
          stat = begin
            File.stat(child_abs)
          rescue StandardError
            next
          end
          snap[child_rel] = [stat.mtime.to_f, stat.size]
        end
      end
    rescue SystemCallError
      nil
    end

    def diff_snapshots(before, after)
      changed = []
      after.each { |path, meta| changed << path if before[path] != meta }
      before.each_key { |path| changed << path unless after.key?(path) }
      changed.sort
    end

    def first_syntax_error(rel_paths)
      rel_paths.each do |rel|
        full = File.join(@dir, rel)
        begin
          RubyVM::InstructionSequence.compile_file(full)
        rescue SyntaxError => e
          detail = e.message.lines.first.to_s.strip
          return [rel, detail]
        end
      end
      nil
    end

    # Recompiles views.rb / locales.rb when source files change. Returns nil on success
    # or an error message string when compilation failed.
    def recompile_assets(changed)
      recompiled = []
      if changed.any? { |rel| rel.start_with?("views/") && rel.end_with?(*Road::Template::EXTENSIONS) }
        views_dir = File.join(@dir, "views")
        if File.directory?(views_dir)
          err_buf = StringIO.new
          code = Road::ViewsCommand.run([views_dir, File.join(@dir, "views.rb")], "road views", @out, err_buf)
          return err_buf.string.strip unless code == 0

          recompiled << "views.rb"
        end
      end
      if changed.any? { |rel| rel.start_with?("locales/") && rel.end_with?(".json") }
        loc_dir = File.join(@dir, "locales")
        if File.directory?(loc_dir)
          err_buf = StringIO.new
          code = Road::I18nCommand.run([loc_dir, File.join(@dir, "locales.rb")], "road i18n", @out, err_buf)
          return err_buf.string.strip unless code == 0

          recompiled << "locales.rb"
        end
      end
      recompiled.each do |rel|
        stat = File.stat(File.join(@dir, rel))
        @snapshot[rel] = [stat.mtime.to_f, stat.size]
      rescue Errno::ENOENT
        @snapshot.delete(rel)
      end
      nil
    end
  end
end
