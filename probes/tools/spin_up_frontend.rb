# frozen_string_literal: true

# CRuby-only probe for `road spin-up` with an opted-in frontend (road.frontend.json):
# untrusted manifest refusal, non-loopback bind refusal, offline --dry-run leaving no
# files, missing tool & missing lockfile refusals before migrations, cold install ->
# migrate -> single-URL serve -> clean SIGINT shutdown, warm offline restart skipping
# bundle and frontend installs with persisted data, and backend-only spin-up without pnpm.
require "fileutils"
require "json"
require "net/http"
require "open3"
require "rbconfig"
require "socket"
require "timeout"
require "tmpdir"
require_relative "../../lib/road/spin_up_command"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin/road")
SPINOFF = Gem.loaded_specs.fetch("spin-off").full_gem_path
GEM_PATHS = (Gem.path + [Gem.default_dir]).uniq.join(File::PATH_SEPARATOR)

def copy_starter(dest)
  FileUtils.mkdir_p(dest)
  File.readlines(File.join(ROOT, "examples/starter/FILES"), chomp: true).each do |rel|
    next if rel.empty? || rel.start_with?("#")

    src = File.join(ROOT, "examples/starter", rel)
    dst = File.join(dest, rel)
    FileUtils.mkdir_p(File.dirname(dst))
    FileUtils.cp(src, dst)
    File.chmod(File.stat(src).mode & 0o777, dst)
  end
  gemfile = %(gem "spin-road", path: #{ROOT.inspect}\n)
  gemfile << %(gem "spin-off", path: #{SPINOFF.inspect}\n)
  gemfile << %(gem "sqlite3"\n)
  File.write(File.join(dest, "Gemfile"), gemfile)
end

def tree_snapshot(dir)
  Dir.glob("**/*", File::FNM_DOTMATCH, base: dir)
    .reject { |p| p == "." || p == ".." || p.end_with?("/.", "/..") }
    .sort
    .map do |rel|
      full = File.join(dir, rel)
      File.directory?(full) ? "d:#{rel}" : "f:#{rel}:#{File.size(full)}"
    end
end

def free_port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }

def port_closed?(port)
  TCPSocket.new("127.0.0.1", port).close
  false
rescue Errno::ECONNREFUSED
  true
end

def read_until(io, pattern, timeout: 15)
  buf = +""
  Timeout.timeout(timeout) do
    buf << io.readpartial(4096) until buf.include?(pattern)
  end
  buf
end

def http_req(port, method, path, body = nil)
  http = Net::HTTP.new("127.0.0.1", port)
  req = Net::HTTP.const_get(method.capitalize).new(path)
  if body
    req["Content-Type"] = "application/json"
    req.body = body
  end
  res = http.request(req)
  "#{res.code} #{res.body}"
end

Dir.mktmpdir("road-spinup-fe") do |base|
  tmp = File.realpath(base)
  home = File.join(tmp, "home")
  fake_bin = File.join(tmp, "fake_bin")
  no_pnpm_bin = File.join(tmp, "no_pnpm_bin")
  FileUtils.mkdir_p([home, fake_bin, no_pnpm_bin])

  # Symlink ruby & bundle into no_pnpm_bin and fake_bin so PATH has zero real node/pnpm
  ruby_dir = File.dirname(RbConfig.ruby)
  bundle_bin = Road::Toolchain.on_path("bundle")
  [no_pnpm_bin, fake_bin].each do |dir|
    File.symlink(RbConfig.ruby, File.join(dir, "ruby"))
    File.symlink(bundle_bin, File.join(dir, "bundle")) if bundle_bin
  end

  proxy_script = File.join(fake_bin, "mock_vite.rb")
  File.write(proxy_script, <<~'RUBY')
    require "net/http"
    require "socket"
    require "uri"
    host = "127.0.0.1"
    port = 5173
    args = ARGV.dup
    until args.empty?
      a = args.shift
      host = args.shift if a == "--host"
      port = args.shift.to_i if a == "--port"
    end
    backend = URI(ENV.fetch("BACKEND_URL"))
    server = TCPServer.new(host, port)
    stop = false
    Signal.trap("TERM") { stop = true; server.close rescue nil }
    Signal.trap("INT") { stop = true; server.close rescue nil }
    until stop
      sock = begin
        server.accept
      rescue IOError, Errno::EBADF
        break
      end
      req_line = sock.gets
      if req_line
        method, path = req_line.split(" ", 3)
        headers = {}
        while (line = sock.gets) && line != "\r\n"
          k, v = line.split(":", 2)
          headers[k.strip.downcase] = v.strip if v
        end
        body = headers["content-length"] ? sock.read(headers["content-length"].to_i) : nil
        if path.start_with?("/items")
          http = Net::HTTP.new(backend.host, backend.port)
          req = Net::HTTP.const_get(method.capitalize).new(path)
          req["Content-Type"] = headers["content-type"] if headers["content-type"]
          req.body = body if body
          res = http.request(req)
          head = +"HTTP/1.1 #{res.code} #{res.message}\r\n"
          res.each_header { |k, v| head << "#{k}: #{v}\r\n" unless k == "transfer-encoding" }
          head << "connection: close\r\n\r\n"
          sock.write(head + res.body.to_s)
        else
          html = "<!doctype html><html><body>SpinUpFE</body></html>"
          sock.write("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{html.bytesize}\r\nConnection: close\r\n\r\n#{html}")
        end
      end
      sock.close rescue nil
    end
  RUBY

  File.write(File.join(fake_bin, "node"), "#!/bin/sh\necho v22.15.0\n")
  File.write(File.join(fake_bin, "pnpm"), <<~SH)
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo 12.18.0; exit 0; fi
    if [ "$1" = "install" ]; then
      mkdir -p node_modules/.bin
      echo "layoutVersion: 5" > node_modules/.modules.yaml
      exit 0
    fi
    if [ "$1" = "run" ] && [ "$2" = "dev" ]; then
      shift 2
      exec "#{RbConfig.ruby}" "#{proxy_script}" "$@"
    fi
    exit 1
  SH
  File.chmod(0o755, File.join(fake_bin, "node"))
  File.chmod(0o755, File.join(fake_bin, "pnpm"))

  base_env = {
    "HOME" => home,
    "GEM_PATH" => GEM_PATHS,
    "GEM_HOME" => Gem.default_dir,
    "TMPDIR" => tmp,
    "LANG" => "en_US.UTF-8"
  }
  env_with_fe = base_env.merge("PATH" => "#{fake_bin}:#{ruby_dir}:/bin:/usr/bin")
  env_no_fe = base_env.merge("PATH" => "#{no_pnpm_bin}:/bin:/usr/bin")

  app = File.join(tmp, "my bookstore")
  copy_starter(app)
  fe = File.join(app, "frontend")
  FileUtils.mkdir_p(fe)
  File.write(File.join(fe, "package.json"), JSON.generate({
    "name" => "bookstore-frontend",
    "engines" => { "node" => ">=22.12.0", "pnpm" => ">=10.0.0" },
    "scripts" => { "dev" => "vite" }
  }))

  # 1. Untrusted manifest refused before side effects
  File.write(File.join(app, "road.frontend.json"), '{"version":1,"dir":"../evil"}')
  before = tree_snapshot(app)
  _, err, st = Open3.capture3(env_with_fe, RbConfig.ruby, ROAD, "spin-up", chdir: app, unsetenv_others: true)
  puts "untrusted: exit=#{st.exitstatus} msg=#{err.include?("untrusted")} unchanged=#{tree_snapshot(app) == before}"

  # Valid manifest (no lockfile yet)
  File.write(File.join(app, "road.frontend.json"), Road::Frontend.default_manifest(adapter: "demo"))

  # 2. Non-loopback bind refused before side effects
  before = tree_snapshot(app)
  _, err, st = Open3.capture3(env_with_fe, RbConfig.ruby, ROAD, "spin-up", "--bind", "0.0.0.0", chdir: app, unsetenv_others: true)
  puts "non_loopback: exit=#{st.exitstatus} msg=#{err.include?("loopback")} unchanged=#{tree_snapshot(app) == before}"

  # 3. Missing lockfile refused before migrations
  db = File.join(tmp, "fe.sqlite3")
  _, err, st = Open3.capture3(env_with_fe.merge("INVENTORY_DB" => db), RbConfig.ruby, ROAD, "spin-up", chdir: app, unsetenv_others: true)
  puts "missing_lockfile: exit=#{st.exitstatus} msg=#{err.include?("lockfile")} no_db=#{!File.exist?(db)}"

  # Add lockfile and clean Gemfile.lock so dry-run sees a fresh project
  File.write(File.join(fe, "pnpm-lock.yaml"), "lockfileVersion: '9.0'\n")
  FileUtils.rm_f(File.join(app, "Gemfile.lock"))

  # 4. Offline --dry-run writes nothing
  before = tree_snapshot(app)
  out, _, st = Open3.capture3(env_with_fe.merge("INVENTORY_DB" => db), RbConfig.ruby, ROAD, "spin-up", "--dry-run", chdir: app, unsetenv_others: true)
  puts "dry_run: exit=#{st.exitstatus} fe_line=#{out.include?("frontend:  frontend/ (pnpm, pnpm-lock.yaml present")} unchanged=#{tree_snapshot(app) == before} no_db=#{!File.exist?(db)}"

  # 5. Missing pnpm tool fails before migrations
  _, err, st = Open3.capture3(env_no_fe.merge("INVENTORY_DB" => db), RbConfig.ruby, ROAD, "spin-up", chdir: app, unsetenv_others: true)
  puts "missing_pnpm: exit=#{st.exitstatus} msg=#{err.include?("pnpm not on PATH")} no_db=#{!File.exist?(db)}"

  # 6. Cold spin-up: installs bundle + frontend deps + migrates + serves HTML & API, clean SIGINT
  p_cold = free_port
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  pid = Process.spawn(env_with_fe.merge("INVENTORY_DB" => db), RbConfig.ruby, ROAD, "spin-up", "--port", p_cold.to_s, "--poll", "0.05",
    chdir: app, out: out_w, err: err_w, pgroup: true, unsetenv_others: true)
  out_w.close
  err_w.close
  begin
    cold_log = read_until(out_r, "listening on http://127.0.0.1:#{p_cold}")
    html = http_req(p_cold, "GET", "/")
    created = http_req(p_cold, "POST", "/items", '{"name":"Atlas","quantity":2}')
    fetched = http_req(p_cold, "GET", "/items/1")
    Process.kill("INT", pid)
    _, st = Timeout.timeout(8) { Process.wait2(pid) }
    pid = nil
    puts "cold: exit=#{st.exitstatus} fe_installed=#{cold_log.include?("installing frontend dependencies")} html=#{html.include?("SpinUpFE")} post=#{created} get=#{fetched} closed=#{port_closed?(p_cold)}"
  ensure
    if pid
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
    out_r.close
    err_r.close
  end

  # 7. Warm offline repeat: skips bundle install AND skips pnpm install, preserves DB row
  p_warm = free_port
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  pid = Process.spawn(env_with_fe.merge("INVENTORY_DB" => db), RbConfig.ruby, ROAD, "spin-up", "--port", p_warm.to_s, "--poll", "0.05",
    chdir: app, out: out_w, err: err_w, pgroup: true, unsetenv_others: true)
  out_w.close
  err_w.close
  begin
    warm_log = read_until(out_r, "listening on http://127.0.0.1:#{p_warm}")
    fetched = http_req(p_warm, "GET", "/items/1")
    Process.kill("TERM", pid)
    _, st = Timeout.timeout(8) { Process.wait2(pid) }
    pid = nil
    puts "warm: exit=#{st.exitstatus} bundle_cached=#{warm_log.include?("bundle up to date")} fe_cached=#{warm_log.include?("frontend dependencies up to date")} no_reinstall=#{!warm_log.include?("installing frontend dependencies")} row=#{fetched} closed=#{port_closed?(p_warm)}"
  ensure
    if pid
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
    out_r.close
    err_r.close
  end

  # 8. Backend-only project works with NO node and NO pnpm on PATH
  plain = File.join(tmp, "plain app")
  copy_starter(plain)
  plain_db = File.join(tmp, "plain.sqlite3")
  p_plain = free_port
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  pid = Process.spawn(env_no_fe.merge("INVENTORY_DB" => plain_db), RbConfig.ruby, ROAD, "spin-up", "--port", p_plain.to_s, "--poll", "0.05",
    chdir: plain, out: out_w, err: err_w, pgroup: true, unsetenv_others: true)
  out_w.close
  err_w.close
  begin
    read_until(out_r, "listening on http://127.0.0.1:#{p_plain}")
    res = http_req(p_plain, "POST", "/items", '{"name":"Plain","quantity":1}')
    Process.kill("TERM", pid)
    _, st = Timeout.timeout(8) { Process.wait2(pid) }
    pid = nil
    puts "plain_no_pnpm: exit=#{st.exitstatus} res=#{res} closed=#{port_closed?(p_plain)}"
  ensure
    if pid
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
    out_r.close
    err_r.close
  end
end
