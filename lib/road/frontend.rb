# frozen_string_literal: true

# Opt-in frontend integration for Road developer commands (CRuby only, never required
# by a compiled app). Keeps spin-road free of frontend templates and runtime
# dependencies: projects opt in via `road.frontend.json`, and optional adapter gems
# (such as `spin-solid` defining `SpinSolid::RoadFrontend`) can supply lifecycle hooks.
require "digest"
require "fileutils"
require "json"
require_relative "../road"
require_relative "toolchain"

class Road
  module Frontend
    MANIFEST = "road.frontend.json"
    ALLOWED_PACKAGE_MANAGERS = %w[pnpm].freeze
    LOOPBACK_HOSTS = %w[127.0.0.1 localhost ::1].freeze
    EXCLUDED_BUILD_EXTS = %w[map].freeze
    ADAPTER_NAME = /\A[a-z][a-z0-9_-]{0,39}\z/
    LOCK_STAMP = ".road-lockfile.sha256"

    BuildResult = Struct.new(:outcome, :seconds, :exit_status, :files, :bytes, :output) do
      def ok? = outcome == :ok
    end

    class Spec
      attr_reader :app_dir, :manifest_path, :adapter, :adapter_module, :dir, :full_dir,
        :package_manager, :lockfile, :lockfile_path, :dist, :scripts, :engines

      def initialize(app_dir:, manifest_path:, adapter:, adapter_module:, dir:, full_dir:,
                     package_manager:, lockfile:, lockfile_path:, dist:, scripts:, engines:)
        @app_dir = app_dir
        @manifest_path = manifest_path
        @adapter = adapter
        @adapter_module = adapter_module
        @dir = dir
        @full_dir = full_dir
        @package_manager = package_manager
        @lockfile = lockfile
        @lockfile_path = lockfile_path
        @dist = dist
        @scripts = scripts
        @engines = engines
      end

      def lockfile_present?
        return false unless File.file?(@lockfile_path)

        Frontend.inside_dir?(@full_dir, @lockfile_path)
      end

      def node_modules_dir = File.join(@full_dir, "node_modules")

      def stamp_path = File.join(node_modules_dir, LOCK_STAMP)

      def lockfile_digest
        return nil unless lockfile_present?

        Digest::SHA256.file(@lockfile_path).hexdigest
      rescue SystemCallError
        nil
      end

      def installed?
        return !!@adapter_module.installed?(self) if @adapter_module&.respond_to?(:installed?)
        return false unless lockfile_present?

        nm = node_modules_dir
        return false unless File.directory?(nm)
        return false unless File.file?(File.join(nm, ".modules.yaml")) || File.directory?(File.join(nm, ".bin"))

        return File.read(stamp_path, encoding: "UTF-8").strip == lockfile_digest if File.file?(stamp_path)

        pnpm_lock = File.join(nm, ".pnpm", "lock.yaml")
        return File.mtime(pnpm_lock) >= File.mtime(@lockfile_path) if File.file?(pnpm_lock)

        File.mtime(nm) >= File.mtime(@lockfile_path)
      rescue SystemCallError
        false
      end

      def record_install_stamp!
        digest = lockfile_digest
        return unless digest && File.directory?(node_modules_dir)

        File.write(stamp_path, "#{digest}\n")
      rescue SystemCallError
        nil
      end

      def prepare_command(offline: false)
        return validate_argv!(@adapter_module.prepare_command(self, offline:), "prepare_command") if @adapter_module&.respond_to?(:prepare_command)

        cmd = [@package_manager, "install", "--frozen-lockfile"]
        cmd << "--offline" if offline
        cmd
      end

      def dev_command(host:, port:, backend_url:)
        if @adapter_module&.respond_to?(:dev_command)
          cmd, extra_env = @adapter_module.dev_command(self, host:, port:, backend_url:)
          return [validate_argv!(cmd, "dev_command"), normalize_env(extra_env)]
        end
        cmd = [@package_manager, "run", "dev", "--host", host.to_s, "--port", port.to_s, "--strictPort"]
        [cmd, { "BACKEND_URL" => backend_url.to_s }]
      end

      def test_commands
        if @adapter_module&.respond_to?(:test_commands)
          list = @adapter_module.test_commands(self)
          return list.map { |label, cmd| [label.to_s, validate_argv!(cmd, "test_commands")] }
        end
        cmds = []
        cmds << ["typecheck", [@package_manager, "run", "typecheck"]] if @scripts.key?("typecheck")
        cmds << ["test", [@package_manager, "run", "test"]] if @scripts.key?("test")
        cmds
      end

      def build_command(out_dir:)
        if @adapter_module&.respond_to?(:build_command)
          cmd, extra_env = @adapter_module.build_command(self, out_dir:)
          return [validate_argv!(cmd, "build_command"), normalize_env(extra_env)]
        end
        cmd = [@package_manager, "run", "build", "--outDir", out_dir.to_s, "--emptyOutDir"]
        [cmd, {}]
      end

      private

      def validate_argv!(cmd, hook_name)
        unless cmd.is_a?(Array) && !cmd.empty? && cmd.all? { |a| a.is_a?(String) && !a.empty? }
          raise ArgumentError, "frontend adapter #{hook_name} must return a non-empty Array of Strings"
        end

        cmd
      end

      def normalize_env(extra_env)
        return {} if extra_env.nil?

        extra_env.each_with_object({}) { |(k, v), h| h[k.to_s] = v.to_s }
      end
    end

    module_function

    def present?(app_dir) = File.file?(File.join(File.expand_path(app_dir), MANIFEST))

    def loopback_host?(host) = LOOPBACK_HOSTS.include?(host.to_s.strip.downcase)

    def inside_dir?(base_dir, target_path)
      real_base = File.realpath(base_dir)
      real_target = File.realpath(target_path)
      real_target == real_base || real_target.start_with?("#{real_base}/")
    rescue SystemCallError
      false
    end

    def default_manifest(adapter:, dir: "frontend", package_manager: "pnpm", lockfile: "pnpm-lock.yaml", dist: "dist")
      data = {
        "version" => 1,
        "adapter" => adapter,
        "dir" => dir,
        "package_manager" => package_manager,
        "lockfile" => lockfile,
        "dist" => dist
      }
      "#{JSON.pretty_generate(data)}\n"
    end

    # Static, side-effect-free inspection of road.frontend.json.
    # Returns [Spec, nil] when opted in and valid, [nil, nil] when not opted in,
    # or [nil, error_message] when the manifest or layout fails trust checks.
    def load(app_dir)
      root = File.expand_path(app_dir)
      manifest_path = File.join(root, MANIFEST)
      return [nil, nil] unless File.file?(manifest_path)

      return [nil, "untrusted #{MANIFEST}: path escapes project directory"] unless inside_dir?(root, manifest_path)

      raw = begin
        JSON.parse(File.read(manifest_path, encoding: "UTF-8"))
      rescue JSON::ParserError => e
        return [nil, "invalid #{MANIFEST}: #{e.message.lines.first.to_s.strip}"]
      rescue SystemCallError => e
        return [nil, "cannot read #{MANIFEST}: #{e.message}"]
      end

      return [nil, "invalid #{MANIFEST}: expected a JSON object"] unless raw.is_a?(Hash)

      version = raw["version"]
      return [nil, "unsupported #{MANIFEST} version #{version.inspect} (expected 1)"] unless version == 1

      adapter = raw["adapter"]
      if !adapter.nil? && (!adapter.is_a?(String) || !ADAPTER_NAME.match?(adapter))
        return [nil, "invalid #{MANIFEST}: adapter must be a lowercase name"]
      end

      dir = raw.fetch("dir", "frontend")
      return [nil, "untrusted #{MANIFEST}: dir #{dir.inspect} must be a safe relative path"] unless dir.is_a?(String) && Road.safe_path?(dir)

      full_dir = File.join(root, dir)
      unless File.directory?(full_dir) && inside_dir?(root, full_dir)
        return [nil, "invalid #{MANIFEST}: frontend directory #{dir.inspect} is missing or escapes project directory"]
      end

      real_full_dir = File.realpath(full_dir)

      pm = raw.fetch("package_manager", "pnpm")
      unless pm.is_a?(String) && ALLOWED_PACKAGE_MANAGERS.include?(pm)
        return [nil, "unsupported #{MANIFEST}: package_manager #{pm.inspect} (supported: #{ALLOWED_PACKAGE_MANAGERS.join(", ")})"]
      end

      lockfile = raw.fetch("lockfile", "pnpm-lock.yaml")
      unless lockfile.is_a?(String) && Road.safe_path?(lockfile)
        return [nil, "untrusted #{MANIFEST}: lockfile #{lockfile.inspect} must be a safe relative path"]
      end

      lockfile_path = File.join(real_full_dir, lockfile)
      if File.exist?(lockfile_path) && !inside_dir?(real_full_dir, lockfile_path)
        return [nil, "untrusted #{MANIFEST}: lockfile #{lockfile.inspect} escapes #{dir}/"]
      end

      dist = raw.fetch("dist", "dist")
      return [nil, "untrusted #{MANIFEST}: dist #{dist.inspect} must be a safe relative path"] unless dist.is_a?(String) && Road.safe_path?(dist)

      pkg_path = File.join(real_full_dir, "package.json")
      unless File.file?(pkg_path) && inside_dir?(real_full_dir, pkg_path)
        return [nil, "invalid #{MANIFEST}: #{dir}/package.json is missing or escapes #{dir}/"]
      end

      pkg = begin
        JSON.parse(File.read(pkg_path, encoding: "UTF-8"))
      rescue JSON::ParserError => e
        return [nil, "invalid #{dir}/package.json: #{e.message.lines.first.to_s.strip}"]
      rescue SystemCallError => e
        return [nil, "cannot read #{dir}/package.json: #{e.message}"]
      end
      return [nil, "invalid #{dir}/package.json: expected a JSON object"] unless pkg.is_a?(Hash)

      scripts = pkg["scripts"].is_a?(Hash) ? pkg["scripts"].select { |k, v| k.is_a?(String) && v.is_a?(String) } : {}
      engines = pkg["engines"].is_a?(Hash) ? pkg["engines"].select { |k, v| k.is_a?(String) && v.is_a?(String) } : {}

      adapter_module = resolve_adapter(adapter) if adapter

      spec = Spec.new(
        app_dir: File.realpath(root),
        manifest_path: File.realpath(manifest_path),
        adapter:,
        adapter_module:,
        dir:,
        full_dir: real_full_dir,
        package_manager: pm,
        lockfile:,
        lockfile_path:,
        dist:,
        scripts:,
        engines:
      )
      [spec, nil]
    end

    def resolve_adapter(name)
      return nil unless name && ADAPTER_NAME.match?(name)

      req_path = "spin_#{name.tr("-", "_")}/road_frontend"
      mod_name = "Spin#{name.split(/[-_]/).map(&:capitalize).join}"
      begin
        require req_path
      rescue LoadError
        return nil
      end
      return nil unless Object.const_defined?(mod_name)

      mod = Object.const_get(mod_name)
      mod.const_defined?(:RoadFrontend) ? mod.const_get(:RoadFrontend) : nil
    end

    def tool_version(bin, flag, env:)
      path = Toolchain.on_path(bin, env:)
      return nil unless path

      r, w = IO.pipe
      pid = Process.spawn(env.to_h, path, flag, in: File::NULL, out: w, err: w, unsetenv_others: true)
      w.close
      out = r.read.to_s.strip
      r.close
      Process.wait(pid)
      return nil unless $?.success?

      m = out.match(/v?(\d+\.\d+\.\d+)/)
      m ? m[1] : out.lines.first.to_s.strip
    rescue SystemCallError
      nil
    end

    def version_satisfies?(actual, constraint)
      return true if constraint.nil? || constraint.empty?

      m = constraint.strip.match(/\A>=\s*(\d+(?:\.\d+){0,2})\z/)
      return true unless m

      Gem::Version.new(actual) >= Gem::Version.new(m[1])
    rescue ArgumentError
      true
    end

    def check_prerequisites(spec, env: ENV, require_installed: false)
      missing = []

      node_path = Toolchain.on_path("node", env:)
      if node_path.nil?
        missing << "Node.js not on PATH (needed for #{spec.dir}/)"
      elsif spec.engines["node"]
        ver = tool_version("node", "-v", env:)
        missing << "Node.js #{ver} (frontend requires #{spec.engines["node"]})" if ver && !version_satisfies?(ver, spec.engines["node"])
      end

      pm_path = Toolchain.on_path(spec.package_manager, env:)
      if pm_path.nil?
        missing << "#{spec.package_manager} not on PATH (needed for #{spec.dir}/)"
      elsif spec.engines[spec.package_manager]
        ver = tool_version(spec.package_manager, "--version", env:)
        if ver && !version_satisfies?(ver, spec.engines[spec.package_manager])
          missing << "#{spec.package_manager} #{ver} (frontend requires #{spec.engines[spec.package_manager]})"
        end
      end

      missing << "frontend lockfile #{spec.dir}/#{spec.lockfile} is missing (locked dependencies are required)" unless spec.lockfile_present?

      if require_installed && !spec.installed?
        missing << "frontend dependencies not installed in #{spec.dir}/ (run road spin-up, or cd #{spec.dir} && #{spec.package_manager} install --frozen-lockfile)"
      end

      if spec.adapter_module&.respond_to?(:check_prerequisites)
        extra = spec.adapter_module.check_prerequisites(spec, env:)
        missing.concat(Array(extra)) if extra
      end

      missing
    end

    def prepare(spec, out: $stdout, err: $stderr, env: ENV)
      missing = check_prerequisites(spec, env:, require_installed: false)
      unless missing.empty?
        missing.each { |item| err.puts "road: missing #{item}" }
        return 1
      end

      if spec.installed?
        out.puts "spin-up: frontend dependencies up to date (#{spec.dir})"
        out.flush
        return 0
      end

      out.puts "spin-up: installing frontend dependencies (#{spec.dir})"
      out.flush

      offline_cmd = spec.prepare_command(offline: true)
      offline_status, = run_group(offline_cmd, chdir: spec.full_dir, env:)
      if offline_status == 0
        spec.record_install_stamp!
        return 0
      end

      online_cmd = spec.prepare_command(offline: false)
      status, output = run_group(online_cmd, chdir: spec.full_dir, env:)
      if status == 0
        spec.record_install_stamp!
        return 0
      end

      err.puts "road: spin-up failed at step 'frontend install' (exit #{status})"
      output.to_s.lines.last(10).each { |line| err.puts "  #{line.rstrip}" unless line.strip.empty? }
      err.puts "road: retry with: cd #{spec.dir} && #{online_cmd.join(" ")}"
      status
    end

    def run_tests(spec, out: $stdout, err: $stderr, env: ENV)
      missing = check_prerequisites(spec, env:, require_installed: true)
      unless missing.empty?
        missing.each { |item| err.puts "road: #{item}" }
        return 1
      end

      cmds = spec.test_commands
      if cmds.empty?
        out.puts "frontend: no test scripts configured in #{spec.dir}/package.json"
        return 0
      end

      cmds.each do |label, cmd|
        status, output = run_group(cmd, chdir: spec.full_dir, env:)
        if status == 0
          out.puts "frontend: #{label}: ok"
          out.flush
        else
          err.puts "frontend: #{label}: failed (exit #{status})"
          output.to_s.lines.last(20).each { |line| err.puts "  #{line.rstrip}" }
          err.flush
          return status
        end
      end
      0
    end

    def build_assets(spec, staging_dir, env: ENV, timeout: 180)
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      missing = check_prerequisites(spec, env:, require_installed: true)
      return BuildResult.new(:failed, 0.0, 1, 0, 0, missing.join("\n")) unless missing.empty?

      FileUtils.rm_rf(staging_dir)
      FileUtils.mkdir_p(File.dirname(staging_dir))

      cmd, extra_env = spec.build_command(out_dir: staging_dir)
      status, output, timed_out = run_group_with_timeout(
        cmd,
        chdir: spec.full_dir,
        env: env.to_h.merge(extra_env),
        timeout:
      )
      seconds = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start).round(1)

      if timed_out
        FileUtils.rm_rf(staging_dir)
        return BuildResult.new(:timeout, seconds, nil, 0, 0, output)
      end

      unless status == 0 && !File.symlink?(staging_dir) && File.directory?(staging_dir)
        FileUtils.rm_rf(staging_dir)
        return BuildResult.new(:failed, seconds, 1, 0, 0, "expected a real asset directory") if status == 0

        return BuildResult.new(:failed, seconds, status, 0, 0, output)
      end

      files, bytes = sanitize_assets!(staging_dir)
      if files == 0
        FileUtils.rm_rf(staging_dir)
        return BuildResult.new(:failed, seconds, 1, 0, 0, "frontend build produced no servable files")
      end

      BuildResult.new(:ok, seconds, 0, files, bytes, output)
    end

    # Strips secrets/dotfiles, sourcemaps, and symlinks from staged asset output,
    # returning [file_count, total_bytes] of the remaining regular files.
    def sanitize_assets!(root_dir)
      real_root = File.realpath(root_dir)
      files = 0
      bytes = 0
      walk = lambda do |dir|
        Dir.children(dir).sort.each do |entry|
          path = File.join(dir, entry)
          if entry.start_with?(".") || File.symlink?(path)
            FileUtils.rm_rf(path)
            next
          end
          if File.directory?(path)
            walk.call(path)
            Dir.rmdir(path) if Dir.empty?(path)
          elsif File.file?(path)
            dot = entry.rindex(".")
            ext = dot ? entry[dot + 1..].downcase : ""
            if EXCLUDED_BUILD_EXTS.include?(ext)
              File.delete(path)
            else
              files += 1
              bytes += File.size(path)
            end
          else
            FileUtils.rm_rf(path)
          end
        end
      end
      walk.call(real_root)
      [files, bytes]
    end

    def run_group(cmd, chdir:, env:)
      status, output, = run_group_with_timeout(cmd, chdir:, env:, timeout: nil)
      [status, output]
    end

    def run_group_with_timeout(cmd, chdir:, env:, timeout:)
      r, w = IO.pipe
      pid = Process.spawn(env.to_h, *cmd, chdir:, pgroup: true, in: File::NULL, out: w, err: w, unsetenv_others: true)
      w.close
      output = +""
      reader = Thread.new do
        output << r.read.to_s
      ensure
        r.close unless r.closed?
      end
      status = nil
      timed_out = false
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
        if timeout
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          while status.nil? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
            _, status = Process.wait2(pid, Process::WNOHANG)
            sleep 0.05 unless status
          end
          if status.nil?
            timed_out = true
            kill_group(pid)
          end
        else
          _, status = Process.wait2(pid)
        end
        reader.join(2)
        code = status ? (status.exitstatus || (128 + status.termsig.to_i)) : 1
        [code, output, timed_out]
      rescue Exception # rubocop:disable Lint/RescueException -- terminate child process group on Interrupt/SIGTERM
        kill_group(pid)
        reader.join(2)
        raise
      ensure
        Signal.trap("INT", prev_int) if prev_int
        Signal.trap("TERM", prev_term) if prev_term
        w.close if w && !w.closed?
        r.close if r && !r.closed?
      end
    rescue SystemCallError => e
      [1, e.message, false]
    end

    def kill_group(pid)
      Process.kill("-TERM", pid)
      10.times do
        return if Process.waitpid(pid, Process::WNOHANG)

        sleep 0.05
      end
      Process.kill("-KILL", pid)
      Process.waitpid(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
  end
end
