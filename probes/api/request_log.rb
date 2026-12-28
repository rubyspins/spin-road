# log_requests: one "METHOD path status duration" line per request on stdout, written
# after the response is complete (filters, handlers and errors included). A fake clock
# that advances 1.5 ms per reading keeps the durations reproducible.
require_relative "../../lib/road"
require_relative "support"

TICKS = [0.0]

class LoggedApp < Road
  log_requests do
    TICKS[0] += 0.0015
    TICKS[0]
  end

  get "/" do
    text "home"
  end

  get "/posts/:id(int)" do |id|
    text "post #{id}"
  end

  get "/slow" do
    TICKS[0] += 2.0 # the route itself takes two seconds
    text "slow"
  end

  get "/boom" do
    raise ArgumentError, "boom"
  end

  post "/halt" do
    halt 422, "no"
  end
end

class QuietApp < Road
  get "/" do
    text "quiet"
  end
end

show(LoggedApp, "GET /", "GET", "/")
show(LoggedApp, "GET /posts/7?x=1", "GET", "/posts/7?x=1")
show(LoggedApp, "GET /slow", "GET", "/slow")
show(LoggedApp, "GET /missing", "GET", "/missing")
show(LoggedApp, "DELETE /", "DELETE", "/")
show(LoggedApp, "POST /halt", "POST", "/halt")
show(LoggedApp, "GET /boom", "GET", "/boom")
show(LoggedApp, "HEAD /", "HEAD", "/")
show(QuietApp, "GET / (not logged)", "GET", "/")
status, _headers, _parts = LoggedApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/posts/9", "QUERY_STRING" => "" })
puts "rack GET /posts/9: #{status}"
