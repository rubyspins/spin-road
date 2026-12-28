# CRuby only: around filters under overlapping Rack calls. Ada's request parks inside its
# around block, after the route ran, while Bob's runs to the end on another thread; Ada's
# then finishes and must carry only her own values. Run: ruby probes/rack/around_threads.rb
require "timeout"
require_relative "../../lib/road"

PARKED = Queue.new
RESUME = Queue.new

class Threads < Road
  around do |req, rest|
    name = req.header("x-name")
    res = rest.call
    if name == "ada"
      PARKED << true
      Timeout.timeout(5) { RESUME.pop }
    end
    res["x-name"] = name
    res
  end

  get "/who" do
    text "route saw #{header("x-name")}"
  end
end

def call(name)
  status, headers, body = Threads.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/who", "QUERY_STRING" => "",
                                        "HTTP_X_NAME" => name, "rack.input" => StringIO.new })
  "#{name}: #{status} x-name=#{headers["x-name"]} #{body.join}"
end

require "stringio"
ada = Thread.new { call("ada") }
Timeout.timeout(5) { PARKED.pop }
puts call("bob")
RESUME << true
puts ada.value
