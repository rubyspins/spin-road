# Server under test for probes/server/check.rb: a Road app on Road::Server.
#
#   PORT=4600 IDLE_TIMEOUT=1 ruby probes/server/app.rb
#   $SPINEL_ROOT/bin/spinel --strict-require probes/server/app.rb -o build/server-app
require_relative "../../lib/road"
require_relative "../../lib/road/server"

class LimitsApp < Road
  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  get "/big/:mb" do |mb|
    text "x" * (mb.to_i * 1024 * 1024)
  end

  post "/echo" do
    text "#{body.bytesize} bytes"
  end

  # A multipart upload: its byte sum read a chunk at a time, then saved under SAVE_DIR.
  post "/upload" do
    file = upload("file")
    halt 400, "no file" unless file
    spooled = !file.path.nil?
    held = file.path ? "" : file.data
    source = Road::Chunks.new(held, file.path)
    sum = 0
    while (chunk = source.read)
      chunk.each_byte { |b| sum = (sum + b) % 4_294_967_296 }
    end
    saved = file.save_as("#{ENV.fetch("SAVE_DIR", "build")}/#{file.filename}")
    mode = format("%o", File.stat(saved).mode & 0o777)
    text "#{file.filename} #{file.size} bytes sum=#{sum} spooled=#{spooled} note=#{form["note"]} mode=#{mode}"
  end

  # Streams a saved file back from disk.
  get "/files/:name" do |name|
    send_file(ENV.fetch("SAVE_DIR", "build"), name, nil)
  end

  # Streams mb MiB of freshly allocated 64 KiB chunks without holding the body in memory.
  get "/stream/:mb" do |mb|
    chunks = mb.to_i * 16
    pad = "x" * 65_500
    stream("application/octet-stream") do |out|
      i = 0
      while i < chunks
        out << "#{i.to_s.rjust(35, "0")}\n#{pad}"
        i += 1
      end
    end
  end
end

# With JOB_LOG set, two jobs: one appends its process id to that file and then blocks for
# a while, as a slow HTTP call would; the other always fails.
class Jobs
  def self.slow
    File.open(ENV.fetch("JOB_LOG"), "a") { |f| f.puts Process.pid }
    sleep 0.6
  end

  def self.broken = raise(ArgumentError, "broken job")
end

# With REQUEST_IDS set, one route answers with its request id: "private" trusts an inbound
# X-Request-Id from loopback peers, "list" only from 10.9.9.9, so a local client is ignored.
class PrivateIdApp < Road
  request_ids(trust_proxy: :private)
  get("/id") { text request_id.to_s }
end

class ListedIdApp < Road
  request_ids(trust_proxy: ["10.9.9.9"])
  get("/id") { text request_id.to_s }
end

mode = ENV.fetch("REQUEST_IDS", "")
handler = if mode == "private"
            PrivateIdApp.handler
          else
            (mode == "list" ? ListedIdApp.handler : LimitsApp.handler)
          end
server = Road::Server.from_env(handler)
if ENV["JOB_LOG"]
  server.every(0.2) { Jobs.slow }
  server.every(0.2) { Jobs.broken }
end
server.run
