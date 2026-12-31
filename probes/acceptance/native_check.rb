# Run with SPINEL_ROOT set to the pinned build. Exercise the real compiler while
# a development server serves requests, then compare the recovered native app.
require "fileutils"
require "net/http"
require "open3"
require "rbconfig"
require "socket"
require "tmpdir"
require_relative "../../lib/road/dev_server"

ROAD_ROOT = File.expand_path("../..", __dir__)
RUBY_CODE = RbConfig.ruby

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def wait_for(description, timeout: 180)
  deadline = now + timeout
  loop do
    result = yield
    return result if result

    raise "timed out waiting for #{description}" if now >= deadline

    sleep 0.02
  end
end

def request(port, path = "/items/probe")
  response = Net::HTTP.start("127.0.0.1", port, nil, open_timeout: 1, read_timeout: 1) { |http| http.get(path) }
  "#{response.code} #{response.body}"
rescue SystemCallError, EOFError, Timeout::Error
  nil
end

def edit(dir, value, extra = "")
  file = File.join(dir, "server.rb")
  File.write("#{file}.pending", <<~RUBY)
    require "road"
    require "road/server"
    def native_dependencies
      require "watch_probe_gem"
      require "watch_probe_include"
      require "watch_probe_second_include"
    end
    #{extra}
    class WatchApp < Road
      get("/items/probe") { text "#{value}" }
    end
    Road::Server.from_env(WatchApp.handler).run
  RUBY
  File.rename("#{file}.pending", file)
  now
end

def free_port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }

def stop(pid)
  return unless pid

  Process.kill("TERM", pid)
  wait_for("process #{pid} to stop", timeout: 10) { Process.wait2(pid, Process::WNOHANG)&.last }
rescue Errno::ESRCH, Errno::ECHILD
  nil
end

def children(pid)
  rows = IO.popen(%w[ps -e -o pid= -o ppid=], &:read).lines.map { |line| line.split.map(&:to_i) }
  direct = rows.filter_map { |child, parent| child if parent == pid }
  direct + direct.flat_map { |child| children(child) }
end

def alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH
  false
end

def setup_frontend(dir, fake_bin)
  frontend = File.join(dir, "frontend")
  FileUtils.mkdir_p(frontend)
  File.write(File.join(dir, "road.frontend.json"), Road::Frontend.default_manifest(adapter: "demo"))
  File.write(File.join(frontend, "package.json"), '{"name":"watch-probe","scripts":{"dev":"proxy"}}')
  File.write(File.join(frontend, "pnpm-lock.yaml"), "lockfileVersion: '9.0'\n")
  FileUtils.mkdir_p(File.join(frontend, "node_modules", ".bin"))
  FileUtils.mkdir_p(fake_bin)
  proxy = File.join(ROAD_ROOT, "probes/fixtures/frontend_proxy.rb")
  File.write(File.join(fake_bin, "node"), "#!/bin/sh\necho v22.15.0\n", perm: 0o755)
  File.write(File.join(fake_bin, "pnpm"), <<~SH, perm: 0o755)
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo 12.18.0; exit 0; fi
    if [ "$1/$2" != "run/dev" ]; then exit 2; fi
    shift 2
    exec "#{RUBY_CODE}" "#{proxy}" "$@"
  SH
  frontend
end

def setup_build_inputs(root, dir)
  gem_path = File.join(root, "local-gem")
  FileUtils.mkdir_p(File.join(gem_path, "lib"))
  File.write(File.join(gem_path, "watch-probe.gemspec"), <<~RUBY)
    Gem::Specification.new do |spec|
      spec.name = "watch-probe"
      spec.version = "1.0.0"
      spec.summary = "Local Road acceptance fixture"
      spec.authors = ["Road contributors"]
      spec.files = ["lib/watch_probe_gem.rb"]
    end
  RUBY
  File.write(File.join(gem_path, "lib/watch_probe_gem.rb"), "WATCH_PROBE_GEM = 1\n")
  File.write(File.join(dir, "Gemfile"), <<~RUBY)
    source "https://rubygems.org"
    gem "spin-road", path: #{ROAD_ROOT.inspect}
    gem "watch-probe", path: "../local-gem"
  RUBY
  ["include dir", "other-include"].zip(%w[watch_probe_include watch_probe_second_include]).each do |folder, name|
    FileUtils.mkdir_p(File.join(dir, folder))
    File.write(File.join(dir, folder, "#{name}.rb"), "#{name.upcase} = 1\n")
  end
end

Dir.mktmpdir("road-watch") do |root|
  dir = File.join(root, "app")
  fake_bin = File.join(root, "bin")
  frontend = setup_frontend(dir, fake_bin)
  setup_build_inputs(root, dir)
  port = free_port
  log = File.join(dir, "server.log")
  compiler = File.expand_path(ENV.fetch("SPINEL_ROOT"))
  fe_pid_file = File.join(root, "frontend.pid")
  env = Road::DevServer.project_bundle_env(dir).merge(
    "TMPDIR" => dir, "SPINEL_ROOT" => compiler, "PATH" => "#{fake_bin}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH")}",
    "MOCK_FE_PID_FILE" => fe_pid_file
  )
  lock_output, lock_status = Open3.capture2e(env, "bundle", "lock", "--local", chdir: dir, unsetenv_others: true)
  raise lock_output unless lock_status.success?

  env["BUNDLE_FROZEN"] = "true"
  road = [RUBY_CODE, File.join(ROAD_ROOT, "bin/road")]
  options = ["--check-native", "--poll", "0.05", "--port", port.to_s, "--gem=watch-probe", "-I", "include dir", "-Iother-include"]
  command = [*road, "server", *options]
  %w[build db views].each { |folder| Dir.mkdir(File.join(dir, folder)) }
  edit(dir, "initial")
  output, status = Open3.capture2e(env.merge("SPINEL_ROOT" => dir), *command, chdir: dir, unsetenv_others: true)
  raise output unless status.exitstatus == 1 && output.include?("cannot start --check-native") && !output.include?("listening on")

  %w[server spin-up].each do |mode|
    output, status = Open3.capture2e(env, *road, mode, "--gem", "watch-probe", chdir: dir, unsetenv_others: true)
    raise output unless status.exitstatus == 2 && output.include?("require --check-native")

    output, status = Open3.capture2e(env, *road, mode, "--check-native", "-I", chdir: dir, unsetenv_others: true)
    raise output unless status.exitstatus == 2 && output.include?("needs a gem name or include directory")
  end
  output, status = Open3.capture2e(env, *road, "spin-up", "--dry-run", *options, chdir: dir, unsetenv_others: true)
  raise output unless status.success? && output.include?("would pass --gem watch-probe -I include\\ dir -I other-include to road-build")

  server = Process.spawn(env, *command, chdir: dir, out: log, err: %i[child out], unsetenv_others: true)
  begin
    seen = ->(text, timeout = 180) { wait_for(text, timeout:) { File.read(log).include?(text) } }
    seen.call("native build passed for generation 1")
    raise "initial HTTP response" unless request(port) == "200 initial"

    fe_pid = File.read(fe_pid_file).to_i
    raise "frontend HTML missing" unless request(port, "/").include?("frontend pid=#{fe_pid}")

    File.write(File.join(frontend, "dev-note.json"), '{"changed":true}')
    sleep 0.35
    raise "frontend edit triggered a native build" if File.read(log).include?("sources changed")

    File.write(File.join(dir, "build/generated.rb"), "def ignored_build_output(\n")
    started = edit(dir, "edited")
    wait_for("edited HTTP response", timeout: 10) { request(port) == "200 edited" }
    response_seconds = now - started
    seen.call("native build passed for generation 2")
    puts format("Good edit: response %.2fs, native build check %.2fs", response_seconds, now - started)

    File.write(File.join(dir, "server.rb"), "def broken(\n")
    seen.call("keeping previous server running", 10)
    raise "syntax failure took the previous app offline" unless request(port) == "200 edited"

    File.write(File.join(dir, "db/migration.rb"), "# Migration changed while the entry has a syntax error")
    wait_for("the migration edit to preserve the previous app", timeout: 10) do
      File.read(log).scan("keeping previous server running").size == 2
    end
    raise "migration edit reloaded the broken app" unless request(port) == "200 edited"

    edit(dir, "refusal", 'def unused; require "watch_probe_missing_dependency"; end')
    wait_for("CRuby response with native-only failure", timeout: 10) { request(port) == "200 refusal" }
    seen.call("native build failed for generation 5")
    raise "missing compiler diagnostic" unless File.read(log).include?("watch_probe_missing_dependency")

    edit(dir, "superseded")
    seen.call("checking native build for generation 6")
    File.write(File.join(dir, "views/probe.erb"), "<p>Intermediate template edit</p>")
    seen.call("sources changed (generation 7)", 10)
    started = edit(dir, "recovered")
    wait_for("recovered CRuby response", timeout: 10) { request(port) == "200 recovered" }
    response_seconds = now - started
    seen.call("native build passed for generation 8")
    recovery_seconds = now - started
    raise "frontend restarted during reload" unless request(port, "/").include?("frontend pid=#{fe_pid}")

    transcript = File.read(log)
    raise transcript unless transcript.include?("discarded native result for generation 6")
    raise transcript if transcript.match?(/native build passed for generation [34567]\b/)
    raise transcript if transcript.include?("checking native build for generation 7")

    native = Dir.glob(File.join(dir, ".road-native-*", "app")).fetch(0)
    native_port = free_port
    native_pid = Process.spawn({ "PORT" => native_port.to_s }, native, out: File::NULL, err: File::NULL)
    begin
      wait_for("matching native response", timeout: 10) { request(native_port) == request(port) && request(port) == "200 recovered" }
    ensure
      stop(native_pid)
    end
    puts format("Recovery: response %.2fs, native build check %.2fs, identical HTTP output", response_seconds, recovery_seconds)

    edit(dir, "interrupt")
    seen.call("checking native build for generation 9")
    pids = wait_for("backend, frontend, build command and compiler", timeout: 10) do
      ids = children(server)
      ids if ids.size >= 4 && ids.include?(fe_pid)
    end
    raise "server did not exit cleanly" unless stop(server)&.success?

    server = nil
    wait_for("all subprocesses to exit", timeout: 10) { pids.none? { |pid| alive?(pid) } }
    raise "private build directory survived shutdown" unless Dir.glob(File.join(dir, ".road-native-*")).empty?

    puts "Frontend proxy, native search paths, syntax failure, native refusal, debounce, stale result and shutdown checks passed"

    server = Process.spawn(env, *road, "spin-up", *options, "--no-reload", chdir: dir, out: log, err: %i[child out], unsetenv_others: true)
    seen.call("native build passed for generation 1")
    raise "spin-up did not serve through the frontend" unless request(port) == "200 interrupt"
    raise "spin-up did not stop" unless stop(server)&.success?

    server = nil
    puts "Spin-up forwarded the native search paths and served through the frontend"
  rescue StandardError
    warn File.read(log)
    raise
  ensure
    stop(server)
  end
end
