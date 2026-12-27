# Server under test for probes/rate_limit_http_check.rb:
# - client_ip resolved lazily without request_ids (single-threaded & threaded)
# - per-process counts across WORKERS=2
# - thread-safe counts under THREADS=4 (road/threads)
# - one limiter however many threads make the first request at once
require_relative "../lib/road"
require_relative "../lib/road/server"
require_relative "../lib/road/threads"
require_relative "../lib/road/rate_limit"

class RateLimitServerApp < Road
  def self.forget_limiter
    @rate_limiter = nil
  end

  # Rounds in which four threads that ask first did not all get the same limiter.
  def self.split_first_uses(rounds)
    split = 0
    rounds.times do
      forget_limiter
      waiting = 4
      lock = Mutex.new
      threads = Array.new(4) do
        Thread.new do
          lock.synchronize { waiting -= 1 }
          Thread.pass while lock.synchronize { waiting } > 0
          rate_limiter.object_id
        end
      end
      split += 1 if threads.map(&:value).uniq.length > 1
    end
    split
  end

  get "/who" do
    text "ip=#{client_ip} remote=#{req.remote_addr.inspect} pid=#{Process.pid}"
  end

  get "/first_use" do
    text "split=#{RateLimitServerApp.split_first_uses(500)}"
  end

  post "/hit" do
    rate_limit "hit", to: 2, within: 60
    text "ok pid=#{Process.pid}"
  end

  post "/concurrent" do
    rate_limit "concurrent", to: 5, within: 60, by: "shared"
    text "ok"
  end
end

Road::Server.from_env(RateLimitServerApp.handler).run
