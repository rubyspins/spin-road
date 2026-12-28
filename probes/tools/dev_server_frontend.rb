# frozen_string_literal: true

# CRuby-only probe for Road::DevServer supervising an opted-in frontend alongside Road:
# loopback-only bind enforcement, plain `road server` refusing missing node_modules
# without installing, occupied port refusal, dual-process readiness, API proxying with
# cookies, Ruby reload keeping frontend alive, frontend edits ignored by Ruby watcher,
# cleanup of both children on frontend crash, and clean SIGINT shutdown with zero orphans.
require "fileutils"
require "json"
require "net/http"
require "rbconfig"
require "socket"
require "stringio"
require "timeout"
require "tmpdir"
require "uri"
require_relative "../../lib/road/dev_server"

ROAD_LIB = File.expand_path("../../lib", __dir__)
ROAD_BIN = File.expand_path("../../bin/road", __dir__)

def read_until(io, pattern, timeout: 10)
  buf = +""
  Timeout.timeout(timeout) do
    buf << io.readpartial(4096) until buf.include?(pattern)
  end
  buf
end

def port_closed?(port)
  TCPSocket.new("127.0.0.1", port).close
  false
rescue Errno::ECONNREFUSED
  true
end

def pid_alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH, Errno::EPERM
  false
end

def atomic_write(path, content)
  tmp = File.join(File.dirname(path), ".#{File.basename(path)}.tmp")
  File.write(tmp, content)
  File.rename(tmp, path)
end

Dir.mktmpdir("road-dev-fe") do |base|
  tmp = File.realpath(base)
  app = File.join(tmp, "app")
  fe = File.join(app, "frontend")
  fake_bin = File.join(tmp, "fake_bin")
  FileUtils.mkdir_p(fe)
  FileUtils.mkdir_p(fake_bin)

  File.write(File.join(app, "road.frontend.json"), Road::Frontend.default_manifest(adapter: "demo"))
  File.write(File.join(fe, "package.json"), JSON.generate({
    "name" => "demo-frontend",
    "scripts" => { "dev" => "mock-vite" }
  }))
  File.write(File.join(fe, "pnpm-lock.yaml"), "lockfileVersion: '9.0'\n")

  File.write(File.join(app, "app.rb"), <<~RUBY)
    require "#{ROAD_LIB}/road"
    class DevFeApp < Road
      get "/items/ping" do
        set_cookie "sid", "cookie-v1", http_only: true
        {version: "v1", seen_cookie: cookie("req_c")}
      end
    end
  RUBY
  File.write(File.join(app, "server.rb"), <<~RUBY)
    require_relative "app"
    require "#{ROAD_LIB}/road/server"
    Road::Server.from_env(DevFeApp.handler).run
  RUBY

  # Fake node + pnpm (runs a tiny Ruby HTTP server that proxies /items* to BACKEND_URL)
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
    File.write(ENV["MOCK_FE_PID_FILE"], Process.pid.to_s) if ENV["MOCK_FE_PID_FILE"]
    exit 42 if ENV["MOCK_FE_FAIL"] == "1"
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
        req_headers = {}
        while (line = sock.gets) && line != "\r\n"
          k, v = line.split(":", 2)
          req_headers[k.strip.downcase] = v.strip if v
        end
        if path == "/__crash"
          sock.write("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbye!")
          sock.close
          exit 9
        elsif path.start_with?("/items")
          http = Net::HTTP.new(backend.host, backend.port)
          req = Net::HTTP::Get.new(path)
          req["Cookie"] = req_headers["cookie"] if req_headers["cookie"]
          res = http.request(req)
          head = +"HTTP/1.1 #{res.code} #{res.message}\r\n"
          res.each_header { |k, v| head << "#{k}: #{v}\r\n" unless k == "transfer-encoding" }
          head << "connection: close\r\n\r\n"
          sock.write(head + res.body.to_s)
        else
          body = "<html>frontend pid=#{Process.pid}</html>"
          sock.write("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        end
      end
      sock.close rescue nil
    end
  RUBY

  File.write(File.join(fake_bin, "node"), "#!/bin/sh\necho v22.15.0\n")
  File.write(File.join(fake_bin, "pnpm"), <<~SH)
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo 12.18.0; exit 0; fi
    if [ "$1" = "run" ] && [ "$2" = "dev" ]; then
      shift 2
      exec "#{RbConfig.ruby}" "#{proxy_script}" "$@"
    fi
    echo "unexpected pnpm call: $*" >&2
    exit 1
  SH
  File.chmod(0o755, File.join(fake_bin, "node"))
  File.chmod(0o755, File.join(fake_bin, "pnpm"))
  fake_env = { "PATH" => "#{fake_bin}:/bin:/usr/bin", "HOME" => tmp }

  # 1. Non-loopback bind refused
  out = StringIO.new
  err = StringIO.new
  code = Road::DevServer.run_cli(["--bind", "0.0.0.0"], "road server", out, err, dir: app)
  puts "non_loopback: code=#{code} msg=#{err.string.include?("loopback")}"

  # 2. Missing node_modules refused by plain road server (no install!)
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  p1 = Process.spawn(fake_env, RbConfig.ruby, ROAD_BIN, "server", "--port", "0", chdir: app,
    out: out_w, err: err_w, pgroup: true, unsetenv_others: true)
  out_w.close
  err_w.close
  _, st1 = Timeout.timeout(5) { Process.wait2(p1) }
  e1 = err_r.read.to_s
  out_r.close
  err_r.close
  puts "missing_deps: code=#{st1.exitstatus} msg=#{e1.include?("not installed")} no_nm=#{!Dir.exist?(File.join(fe, "node_modules"))}"

  # Mark frontend installed (as road spin-up would)
  FileUtils.mkdir_p(File.join(fe, "node_modules", ".bin"))
  File.write(File.join(fe, "node_modules", ".modules.yaml"), "layoutVersion: 5\n")

  # 3. Occupied port refused fast
  blocker = TCPServer.new("127.0.0.1", 0)
  busy_port = blocker.addr[1]
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  p2 = Process.spawn(fake_env, RbConfig.ruby, ROAD_BIN, "server", "--port", busy_port.to_s, chdir: app,
    out: out_w, err: err_w, pgroup: true, unsetenv_others: true)
  out_w.close
  err_w.close
  _, st2 = Timeout.timeout(5) { Process.wait2(p2) }
  e2 = err_r.read.to_s
  out_r.close
  err_r.close
  blocker.close
  puts "busy_port: code=#{st2.exitstatus} msg=#{e2.include?("already in use")}"

  # 4. Full supervised session: HTML, API proxy + cookies, Ruby reload keeps frontend alive,
  #    frontend edit ignored by Ruby watcher, clean SIGINT stops both children.
  port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
  fe_pid_file = File.join(tmp, "fe.pid")
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  env4 = fake_env.merge("MOCK_FE_PID_FILE" => fe_pid_file)
  pid = Process.spawn(env4, RbConfig.ruby, ROAD_BIN, "server", "--port", port.to_s, "--poll", "0.05",
    chdir: app, out: out_w, err: err_w, pgroup: true, unsetenv_others: true)
  out_w.close
  err_w.close
  begin
    banner = read_until(out_r, "listening on http://127.0.0.1:#{port}")
    fe_pid = File.read(fe_pid_file).to_i
    puts "ready: #{banner.include?("listening on http://127.0.0.1:#{port}")}"

    html_res = Net::HTTP.get_response("127.0.0.1", "/", port)
    puts "html: code=#{html_res.code} ok=#{html_res.body.include?("<html>frontend")}"

    http = Net::HTTP.new("127.0.0.1", port)
    api_req = Net::HTTP::Get.new("/items/ping")
    api_req["Cookie"] = "req_c=hello"
    api_res = http.request(api_req)
    puts "proxy_v1: code=#{api_res.code} body=#{api_res.body} set_cookie=#{api_res["set-cookie"].to_s.include?("sid=cookie-v1")}"

    # Edit frontend file: Ruby backend must NOT reload
    sleep 0.05
    File.write(File.join(fe, "note.json"), '{"x":1}')
    sleep 0.15

    # Edit Ruby app.rb: backend reloads to v2, frontend PID stays identical!
    atomic_write(File.join(app, "app.rb"), <<~RUBY)
      require "#{ROAD_LIB}/road"
      class DevFeApp < Road
        get "/items/ping" do
          set_cookie "sid", "cookie-v2", http_only: true
          {version: "v2", seen_cookie: cookie("req_c")}
        end
      end
    RUBY
    reload_out = read_until(out_r, "listening on http://127.0.0.1:#{port}")
    api_res2 = http.request(api_req)
    puts "reload_v2: reloaded=#{reload_out.include?("reloading (app.rb)")} same_fe=#{File.read(fe_pid_file).to_i == fe_pid} body=#{api_res2.body}"

    # Clean SIGINT stops both children
    Process.kill("INT", pid)
    _, st4 = Timeout.timeout(5) { Process.wait2(pid) }
    pid = nil
    sleep 0.05
    puts "sigint: code=#{st4.exitstatus} port_closed=#{port_closed?(port)} fe_dead=#{!pid_alive?(fe_pid)}"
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

  # 5. Frontend crash stops supervisor and cleans up backend child
  port5 = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  pid5 = Process.spawn(fake_env, RbConfig.ruby, ROAD_BIN, "server", "--port", port5.to_s, "--poll", "0.05",
    chdir: app, out: out_w, err: err_w, pgroup: true, unsetenv_others: true)
  out_w.close
  err_w.close
  begin
    read_until(out_r, "listening on http://127.0.0.1:#{port5}")
    begin
      Net::HTTP.get_response("127.0.0.1", "/__crash", port5)
    rescue StandardError
      nil
    end
    _, st5 = Timeout.timeout(5) { Process.wait2(pid5) }
    pid5 = nil
    e5 = err_r.read.to_s
    puts "fe_crash: code=#{st5.exitstatus} msg=#{e5.include?("frontend server exited")} port_closed=#{port_closed?(port5)}"
  ensure
    if pid5
      begin
        Process.kill("KILL", -pid5)
      rescue StandardError
        nil
      end
      begin
        Process.wait(pid5)
      rescue StandardError
        nil
      end
    end
    out_r.close
    err_r.close
  end
end
