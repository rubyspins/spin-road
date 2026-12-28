# CRuby-only Rack probe for request_ids: REMOTE_ADDR proxy policies, malformed
# HTTP_X_REQUEST_ID rejection, and multi-threaded parallel request isolation.
require_relative "../../lib/road"

class RackPrivateApp < Road
  RACK_SEQ = [0]
  request_ids(trust_proxy: :private) do
    RACK_SEQ[0] += 1
    "rk-#{RACK_SEQ[0]}"
  end
  get("/id") { text request_id }
end

class RackParallelApp < Road
  request_ids

  get "/work/:n" do |n|
    rid1 = request_id
    Thread.pass
    rid2 = req.request_id
    text "#{n}:#{rid1}:#{rid1 == rid2}"
  end
end

def rack_call(app, path, remote_addr: nil, x_rid: nil)
  env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "" }
  env["REMOTE_ADDR"] = remote_addr if remote_addr
  env["HTTP_X_REQUEST_ID"] = x_rid if x_rid
  status, headers, body = app.call(env)
  [status, headers["x-request-id"], body.join]
end

puts "loopback valid: #{rack_call(RackPrivateApp, "/id", remote_addr: "127.0.0.1", x_rid: "edge-1").inspect}"
puts "public rejected: #{rack_call(RackPrivateApp, "/id", remote_addr: "198.51.100.7", x_rid: "edge-2").inspect}"
puts "duplicate comma rejected: #{rack_call(RackPrivateApp, "/id", remote_addr: "127.0.0.1", x_rid: "a, b").inspect}"
puts "crlf rejected: #{rack_call(RackPrivateApp, "/id", remote_addr: "127.0.0.1", x_rid: "bad\r\nid").inspect}"

# 8 parallel threads x 25 requests = 200 concurrent requests: zero leakage, 200 distinct IDs.
ids = []
lock = Mutex.new
mismatches = 0
threads = 8.times.map do |t|
  Thread.new do
    25.times do |i|
      status, hdr, body = rack_call(RackParallelApp, "/work/#{t}-#{i}")
      expected_body = "#{t}-#{i}:#{hdr}:true"
      lock.synchronize do
        ids << hdr
        mismatches += 1 unless status == 200 && Road.valid_request_id?(hdr) && body == expected_body
      end
    end
  end
end
threads.each(&:join)
puts "parallel rack: total=#{ids.length} unique=#{ids.uniq.length} mismatches=#{mismatches}"
