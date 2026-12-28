# Server under test for probes/lifecycle/check.rb: requests, uploads, a streamed file, a
# WebSocket and a periodic job, so the checker can stop and restart it at awkward moments.
#
#   PORT=4900 WORKERS=2 SHUTDOWN_TIMEOUT=1 MARK_DIR=build/lifecycle ruby probes/lifecycle/app.rb
#   $SPINEL_ROOT/bin/spinel --strict-require probes/lifecycle/app.rb -o build/lifecycle-app
#
# MARK_DIR receives one file per event the checker waits for (a handler that started, a
# job run that began or ended, a socket the server closed), named so that no two
# processes write the same file.
require_relative "../../lib/road"
require_relative "../../lib/road/server"

class Marks
  def self.put(name) = File.write("#{ENV.fetch("MARK_DIR", "build")}/#{name}", "#{Process.pid}\n")
end

class LifeSocket
  def opened(socket) = socket.send_text("opened")
  def received(socket, data) = socket.send_text(data)
  def closed(_socket) = Marks.put("ws-closed-#{Process.pid}")
end

class LifeApp < Road
  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  # A handler still working when SIGTERM arrives.
  get "/slow/:ms" do |ms|
    Marks.put("slow-started-#{Process.pid}")
    sleep ms.to_i / 1000.0
    text "slow done after #{ms} ms"
  end

  post "/upload" do
    file = upload("file")
    halt 400, "no file" unless file
    Marks.put("upload-handled-#{Process.pid}")
    text "#{file.filename} #{file.size} bytes"
  end

  get "/files/:name" do |name|
    send_file(ENV.fetch("MARK_DIR", "build"), name, nil)
  end

  get "/ws" do
    websocket(LifeSocket.new)
  end
end

# One job: marks its start and end, sleeping JOB_MS in between.
class LifeJob
  def self.run
    stamp = "#{Process.pid}-#{Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)}"
    Marks.put("job-start-#{stamp}")
    sleep ENV.fetch("JOB_MS", "0").to_i / 1000.0
    Marks.put("job-end-#{stamp}")
  end
end

server = Road::Server.from_env(LifeApp.handler)
server.every(ENV.fetch("JOB_EVERY", "0.3").to_f) { LifeJob.run } if ENV["JOBS"] == "1"
server.run
