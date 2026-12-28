# CRuby-only probe for `road server` (Road::DevServer): readiness reporting, file-change
# reload, keeping the last working version running on a syntax error, clean SIGTERM
# shutdown with no orphan child, and CLI validation.
require "net/http"
require "socket"
require "stringio"
require "timeout"
require "tmpdir"
require_relative "../../lib/road/dev_server"

ROAD_LIB = File.expand_path("../../lib", __dir__)
ROAD_BIN = File.expand_path("../../bin/road", __dir__)

def fetch(port, path = "/")
  res = Net::HTTP.get_response("127.0.0.1", path, port)
  "#{res.code} #{res.body}"
end

def atomic_write(path, content)
  tmp = File.join(File.dirname(path), ".#{File.basename(path)}.tmp")
  File.write(tmp, content)
  File.rename(tmp, path)
end

def read_until(io, pattern, timeout: 8)
  buf = +""
  Timeout.timeout(timeout) do
    buf << io.readpartial(4096) until buf.include?(pattern)
  end
  buf
end

# 1. CLI error checks
Dir.mktmpdir do |empty_dir|
  out = StringIO.new
  err = StringIO.new
  c = Road::DevServer.run_cli([], "road server", out, err, dir: empty_dir)
  puts "missing entry: code=#{c} err=#{err.string.include?("no server.rb or config.ru")}"

  err.truncate(0)
  err.rewind
  c = Road::DevServer.run_cli(["--port", "abc"], "road server", out, err, dir: empty_dir)
  puts "bad port: code=#{c} err=#{err.string.include?("invalid --port")}"

  err.truncate(0)
  err.rewind
  c = Road::DevServer.run_cli(["--bogus"], "road server", out, err, dir: empty_dir)
  puts "bad flag: code=#{c} err=#{err.string.include?("unknown option")}"
end

# 2. Live reload + syntax-error resilience + views/locales auto-recompile + clean SIGTERM shutdown
Dir.mktmpdir do |dir|
  Dir.mkdir(File.join(dir, "views"))
  Dir.mkdir(File.join(dir, "locales"))
  File.write(File.join(dir, "views/home.erb"), "<%# locals: (msg:) %><p><%= msg %></p>\n")
  File.write(File.join(dir, "locales/en.json"), '{"hello":"hi-1"}')
  raise "views precompile" unless Road::ViewsCommand.run([File.join(dir, "views"), File.join(dir, "views.rb")], "road views", StringIO.new,
    StringIO.new) == 0
  raise "i18n precompile" unless Road::I18nCommand.run([File.join(dir, "locales"), File.join(dir, "locales.rb")], "road i18n", StringIO.new,
    StringIO.new) == 0

  File.write(File.join(dir, "app.rb"), <<~RUBY)
    require "#{ROAD_LIB}/road"
    require "#{ROAD_LIB}/road/i18n"
    require_relative "views"
    require_relative "locales"
    class DevProbeApp < Road
      translations Locales, default: "en"
      get("/") { html Views.home(msg: "v1:\#{t("hello")}") }
    end
  RUBY
  File.write(File.join(dir, "server.rb"), <<~RUBY)
    require_relative "app"
    require "#{ROAD_LIB}/road/server"
    Road::Server.from_env(DevProbeApp.handler).run
  RUBY

  port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  pid = Process.spawn(RbConfig.ruby, ROAD_BIN, "server", "--port", port.to_s, "--poll", "0.05",
    chdir: dir, out: out_w, err: err_w, pgroup: true)
  out_w.close
  err_w.close
  begin
    banner = read_until(out_r, "listening on http://127.0.0.1:#{port}")
    puts "boot ready: #{banner.include?("listening on http://127.0.0.1:#{port}")}"
    puts "v1: #{fetch(port)}"

    # Introduce a Ruby syntax error: previous v1 server must stay up!
    sleep 0.05
    atomic_write(File.join(dir, "app.rb"), "class DevProbeApp < Road\n  def broken(\n")
    err_log = read_until(err_r, "keeping previous server running")
    puts "syntax error kept previous: #{err_log.include?("syntax error in app.rb")}"
    puts "during syntax error: #{fetch(port)}"

    # Fix app.rb to v2: server must reload and answer v2!
    sleep 0.05
    atomic_write(File.join(dir, "app.rb"), <<~RUBY)
      require "#{ROAD_LIB}/road"
      require "#{ROAD_LIB}/road/i18n"
      require_relative "views"
      require_relative "locales"
      class DevProbeApp < Road
        translations Locales, default: "en"
        get("/") { html Views.home(msg: "v2:\#{t("hello")}") }
      end
    RUBY
    reloaded = read_until(out_r, "listening on http://127.0.0.1:#{port}")
    puts "reloaded: #{reloaded.include?("reloading (app.rb)")}"
    puts "v2: #{fetch(port)}"

    # Broken ERB keeps previous server running; fixing auto-recompiles views.rb and reloads!
    sleep 0.05
    atomic_write(File.join(dir, "views/home.erb"), "<% if broken %><p>x</p>\n")
    erb_err = read_until(err_r, "keeping previous server running")
    puts "broken erb kept previous: #{erb_err.include?("not valid Ruby")} body=#{fetch(port)}"
    sleep 0.05
    atomic_write(File.join(dir, "views/home.erb"), "<%# locals: (msg:) %><b><%= msg %></b>\n")
    read_until(out_r, "listening on http://127.0.0.1:#{port}")
    puts "views recompiled: #{fetch(port)}"

    # Broken locale JSON keeps previous server running; fixing auto-recompiles locales.rb and reloads!
    sleep 0.05
    atomic_write(File.join(dir, "locales/en.json"), "{broken")
    json_err = read_until(err_r, "keeping previous server running")
    puts "broken locale kept previous: #{json_err.include?("invalid JSON")} body=#{fetch(port)}"
    sleep 0.05
    atomic_write(File.join(dir, "locales/en.json"), '{"hello":"hi-2"}')
    read_until(out_r, "listening on http://127.0.0.1:#{port}")
    puts "locales recompiled: #{fetch(port)}"

    # Clean SIGTERM stops parent and child with zero orphans
    Process.kill("TERM", pid)
    _, status = Timeout.timeout(5) { Process.wait2(pid) }
    pid = nil
    port_closed = begin
      TCPSocket.new("127.0.0.1", port).close
      false
    rescue Errno::ECONNREFUSED
      true
    end
    puts "shutdown: exit=#{status.exitstatus} port_closed=#{port_closed}"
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
