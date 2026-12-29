# Run with SPINEL_ROOT set to the pinned build. Exercise the real compiler while
# a development server serves requests, then compare the recovered native app.
require "net/http"
require "open3"
require "rbconfig"
require "socket"
require "tmpdir"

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

def request(port)
  response = Net::HTTP.start("127.0.0.1", port, nil, open_timeout: 1, read_timeout: 1) { |http| http.get("/") }
  "#{response.code} #{response.body}"
rescue SystemCallError, EOFError, Timeout::Error
  nil
end

def edit(dir, value, extra = "")
  file = File.join(dir, "server.rb")
  File.write("#{file}.pending", <<~RUBY)
    require "road"
    require "road/server"
    #{extra}
    class WatchApp < Road
      get("/") { text "#{value}" }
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

Dir.mktmpdir("road-watch") do |dir|
  port = free_port
  log = File.join(dir, "server.log")
  compiler = File.expand_path(ENV.fetch("SPINEL_ROOT"))
  env = { "RUBYLIB" => File.join(ROAD_ROOT, "lib"), "TMPDIR" => dir, "SPINEL_ROOT" => compiler }
  command = [RUBY_CODE, File.join(ROAD_ROOT, "bin/road"), "server", "--check-native", "--poll", "0.05", "--port", port.to_s]
  %w[build db views].each { |folder| Dir.mkdir(File.join(dir, folder)) }
  edit(dir, "initial")
  output, status = Open3.capture2e(env.merge("SPINEL_ROOT" => dir), *command, chdir: dir)
  raise output unless status.exitstatus == 1 && output.include?("cannot start --check-native") && !output.include?("listening on")

  server = Process.spawn(env, *command, chdir: dir, out: log, err: %i[child out])
  begin
    seen = ->(text, timeout = 180) { wait_for(text, timeout:) { File.read(log).include?(text) } }
    seen.call("native build passed for generation 1")
    raise "initial HTTP response" unless request(port) == "200 initial"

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
    pids = wait_for("backend, build command and compiler", timeout: 10) { children(server).then { |ids| ids if ids.size >= 3 } }
    raise "server did not exit cleanly" unless stop(server)&.success?

    server = nil
    wait_for("all subprocesses to exit", timeout: 10) { pids.none? { |pid| alive?(pid) } }
    raise "private build directory survived shutdown" unless Dir.glob(File.join(dir, ".road-native-*")).empty?

    puts "Syntax failure, native refusal, debounce, stale result and shutdown checks passed"
  rescue StandardError
    warn File.read(log)
    raise
  ensure
    stop(server)
  end
end
