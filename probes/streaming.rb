# Streaming HTTP responses parity app (probes/streaming_check.rb).
require_relative "../lib/road/server"
require_relative "../lib/road/session"
require_relative "../lib/road/conditional_get"

SECRET = "0123456789abcdef0123456789abcdef"
STOP_MARKER = ENV.fetch("STOP_MARKER", "")
STEP_TRIGGER = ENV.fetch("STEP_TRIGGER", "")

class StreamApp < Road
  sessions secret: SECRET

  STATS = {
    "export_runs" => 0,
    "etag_runs" => 0,
    "error_ensures" => 0,
    "vanished_ensures" => 0,
    "slow_ensures" => 0
  }

  after do
    set_header "x-after", "ran"
  end

  get "/up" do
    { ok: true }
  end

  get "/stats" do
    STATS
  end

  get "/session-check" do
    { exported: session["exported"].to_s }
  end

  get "/export.csv" do
    session["exported"] = "yes"
    stream("text/csv") do |out|
      STATS["export_runs"] += 1
      out << "id,name\n"
      out << "" # empty chunk is ignored
      out << "1,雪\n"
      out << ("2," + ("a" * 5000) + "\n") # exercises large-chunk zero-copy path
    end
  end

  get "/params" do
    stream("text/plain") { |out| out << "n=#{params["n"]} a=#{header("x-a")}\n" }
  end

  get "/incremental" do
    stream("text/plain") do |out|
      out << "first\n"
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
      sleep 0.02 until (!STEP_TRIGGER.empty? && File.exist?(STEP_TRIGGER)) ||
                       Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      out << "second\n"
    end
  end

  get "/etag.csv" do
    etag "csv-v1"
    stream("text/csv") do |out|
      STATS["etag_runs"] += 1
      out << "a,b\n1,2\n"
    end
  end

  # Every byte value, in chunks around the sizes where the server writes differently, with a NUL
  # byte on both sides of each boundary.
  ALL_BYTES = (0..255).to_a.pack("C*")
  BINARY_SIZES = [1, 2, 4094, 4095, 4096, 4097, 65_536, 4_000_000]

  get "/binary" do
    stream("application/octet-stream") do |out|
      BINARY_SIZES.each { |size| out << "\0#{(ALL_BYTES * ((size / 256) + 1)).byteslice(0, size)}\0".b }
    end
  end

  # The same bytes in one response with a length, which the event loop sends.
  get "/binary-whole" do
    res.file "application/octet-stream", BINARY_SIZES.map { |size| "\0#{(ALL_BYTES * ((size / 256) + 1)).byteslice(0, size)}\0".b }.join.b
  end

  # The open descriptors of this process.
  get "/descriptors" do
    { open: Dir.children("/dev/fd").size }
  end

  get "/boom-before" do
    raise "boom before"
  end

  get "/boom-mid" do
    stream("text/plain") do |out|
      out << "part1\n"
      raise "boom halfway"
    ensure
      STATS["error_ensures"] += 1
    end
  end

  get "/vanish" do
    stream("application/octet-stream") do |out|
      block = "v" * 16_384
      loop do
        begin
          out << block
        rescue StandardError
          # Road::StreamClosed < Exception must bypass rescue => e
          raise "unexpected StandardError rescue"
        end
        sleep 0.005
      end
    ensure
      STATS["vanished_ensures"] += 1
    end
  end

  get "/slow" do
    stream("application/octet-stream") do |out|
      block = "s" * 65_536
      loop do
        out << block
      end
    ensure
      STATS["slow_ensures"] += 1
    end
  end

  get "/shutdown-short" do
    stream("text/plain") do |out|
      out << "begin\n"
      sleep 0.25
      out << "end\n"
    end
  end

  get "/shutdown-long" do
    stream("text/plain") do |out|
      loop do
        out << "tick\n"
        sleep 0.05
      end
    ensure
      File.write(STOP_MARKER, "ensured") unless STOP_MARKER.empty?
    end
  end
end

Road::Server.from_env(StreamApp.handler).run
