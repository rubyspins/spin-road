# CRuby only: per-route body limits under Rack. A stated Content-Length over the route's
# max_body is answered 413 before anything runs; a body without one (chunked, which Puma
# passes on as rack.input) is read up to the limit and refused past it. Routes without
# max_body keep Rack's behaviour: no limit from Road. Run: ruby probes/rack/body_limit.rb
require "stringio"
require_relative "../../lib/road"

$runs = 0

class RackLimits < Road
  before { $runs += 1 }

  post "/upload", max_body: 3000 do
    { bytes: body.bytesize }
  end

  post "/other" do
    { bytes: body.bytesize }
  end
end

def call(path, body, length: body.bytesize)
  env = { "REQUEST_METHOD" => "POST", "PATH_INFO" => path, "QUERY_STRING" => "", "rack.input" => StringIO.new(body) }
  env["CONTENT_LENGTH"] = length.to_s if length
  before = $runs
  status, _headers, chunks = RackLimits.call(env)
  "#{status} #{chunks.join} (route runs: #{$runs - before})"
end

raise "untrusted size" unless call("/upload", "a" * 3001, length: 1) == "413  (route runs: 0)"
raise "malformed size" unless call("/upload", "abc", length: "bad") == "400  (route runs: 0)"

puts "exactly the limit: #{call("/upload", "a" * 3000)}"
puts "one byte over: #{call("/upload", "a" * 3001)}"
puts "stated length over, short body: #{call("/upload", "a" * 10, length: 5000)}"
puts "chunked within the limit: #{call("/upload", "a" * 3000, length: nil)}"
puts "chunked one byte over: #{call("/upload", "a" * 3001, length: nil)}"
puts "no max_body, 100 KiB: #{call("/other", "a" * 102_400)}"
begin
  Class.new(Road) { post("/x", max_body: -1) { nil } }
rescue ArgumentError => e
  puts "max_body: -1: #{e.message}"
end

class SpoolCheck < Road
  post "/large", max_body: Road::SPOOL_AT + 1 do
    text req.body_path
  end
end

# A short-reading Rack stream must not truncate a body or bypass the cap.
class ShortInput < StringIO
  def read(n) = super([n, 1024].min)
end
[1, 2].each do |extra|
  input = ShortInput.new("a" * (Road::SPOOL_AT + extra))
  status, _, chunks = SpoolCheck.call("REQUEST_METHOD" => "POST", "PATH_INFO" => "/large", "rack.input" => input)
  if extra == 1
    raise "spool or cleanup failed" unless status == 200 && !chunks.join.empty? && !File.exist?(chunks.join)
  else
    raise "oversize stream accepted" unless status == 413
  end
end

# Invalid Rack reads must not silently disappear from the spooled body.
class BrokenInput < StringIO
  def read(n) = super && 42
end

request = Road::Request.new
request.reset("POST", "/large", "", "", nil,
  { "CONTENT_LENGTH" => (Road::SPOOL_AT + 1).to_s, "rack.input" => BrokenInput.new("bad") })
begin
  request.body_path
  raise "invalid spool chunk accepted"
rescue TypeError => e
  raise unless e.message.include?("rack.input")
ensure
  request.cleanup
end
