# CRuby-only probe for `road profile`: it attaches to an app that knows nothing about it, also to
# a database opened by a request, and reports the last start that was used. A stand-in for
# spin-profiler keeps downloads and timings out of it.
require "net/http"
require "socket"
require "stringio"
require "timeout"
require "tmpdir"
require_relative "../../lib/road/profile_command"

ROOT = File.expand_path("../..", __dir__)

def write(path, text)
  FileUtils.mkdir_p(File.dirname(path))
  File.write("#{path}.new", text)
  File.rename("#{path}.new", path) # at once, so that an edit is one reload
end

def profile(dir, *args)
  out = StringIO.new
  err = StringIO.new
  status = Road::ProfileCommand.run_cli(args, "road profile", out, err, dir:)
  puts "#{status} #{out.string}#{err.string}"
end

def get(port, path)
  Timeout.timeout(15) do
    Net::HTTP.get("127.0.0.1", path, port)
  rescue SystemCallError, EOFError
    sleep 0.05
    retry
  end
end

def app(dir, version)
  write(File.join(dir, "app.rb"), <<~RUBY)
    require "road"
    require "spinoff"
    class ProfiledApp < Road
      def self.db = @db ||= Spinoff::Database.new
      get("/v") { text "#{version}" }
      get("/books") do
        ProfiledApp.db.read
        text "books"
      end
    end
  RUBY
end

Dir.mktmpdir do |tmp|
  dir = File.join(tmp, "shop")
  gem = File.join(tmp, "profiler")
  puts "-- refusals"
  write(File.join(dir, "config.ru"), "")
  profile(dir)
  write(File.join(dir, "server.rb"), <<~RUBY)
    require_relative "app"
    require "road/server"
    Road::Server.from_env(ProfiledApp.handler).run
  RUBY
  profile(dir)
  write(File.join(dir, "Gemfile"), "")
  profile(dir)
  profile(dir, "--check-native")

  write(File.join(gem, "spin-profiler.gemspec"), <<~RUBY)
    Gem::Specification.new { |s| s.name = "spin-profiler"; s.version = "0.5.1"; s.summary = s.author = "stand-in"; s.files = []; s.bindir = "exe"; s.executables = ["spin-profiler"] }
  RUBY
  write(File.join(gem, "lib/spin_profiler.rb"), <<~RUBY)
    module SpinProfiler
      def self.detach(sink) = sink.seen("detached")
      class Collector
        def initialize(run:, capture_path:, **) = @path = capture_path
        def mark_attached = nil
        def seen(what) = File.write(@path, what + "\\n", mode: "a")
        def request_start(*) = seen(%({"kind":"request.start"}))
        def method_missing(*) = 0
        def respond_to_missing?(*) = true
      end
    end
  RUBY
  write(File.join(gem, "lib/spinoff.rb"), <<~RUBY)
    module Spinoff
      class Database
        attr_writer :observer
        def initialize = @observer = nil
        def read = @observer.seen("query")
      end
    end
  RUBY
  write(File.join(gem, "exe/spin-profiler"), <<~'RUBY')
    puts "#{ARGV[0]} #{ARGV[1].sub(/\d{8}-\d{6}-\d+/, "SESSION")}"
    puts File.read(ARGV[1]) if ARGV[0] == "summary"
  RUBY
  prism = Gem::Specification.find_by_name("prism").version
  write(File.join(dir, "Gemfile"), <<~RUBY)
    source "https://rubygems.org"
    gem "prism", "#{prism}"
    gem "spin-road", path: #{ROOT.inspect}
    gem "spin-profiler", path: #{gem.inspect}
  RUBY
  app(dir, 1)

  port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
  log = File.join(tmp, "log")
  start = lambda do |&block|
    pid = Process.spawn(RbConfig.ruby, File.join(ROOT, "bin/road"), "profile", "--port", port.to_s, "--poll", "0.05", chdir: dir, out: log, err: log)
    begin
      block.call
    rescue Timeout::Error
      puts "timed out", File.read(log)
    ensure
      Process.kill("INT", pid)
      _, status = Process.wait2(pid)
    end
    puts "exit #{status.exitstatus}", File.read(log).lines.grep_v(/listening|^\s*$/).map { |line| line.sub(/\d{8}-\d{6}-\d+/, "SESSION") }
  end

  puts "-- a database opened by a request, then an edit that is never used"
  start.call do
    puts get(port, "/books")
    app(dir, 2)
    Timeout.timeout(15) { sleep 0.05 until Dir[File.join(dir, "build/profile/*-2.jsonl")].any? || File.read(log).scan("listening on http").size >= 2 }
  end
  puts "-- no request"
  start.call { Timeout.timeout(15) { sleep 0.05 until File.read(log).include?("listening on http") } }
  puts "the app's own files: #{Dir.children(dir).sort.join(" ")}"
  puts "captures folder: #{(File.stat(File.join(dir, "build/profile")).mode & 0o777).to_s(8)}"
end
