# CRuby only: stream under Rack (StreamBody#each) and Road::Testing::Client checks.
require "timeout"
require_relative "../../lib/road"
require_relative "../../lib/road/session"
require_relative "../../lib/road/conditional_get"
require_relative "../../lib/road/testing"

class RackStreamApp < Road
  sessions secret: "0123456789abcdef0123456789abcdef"

  STATS = { "runs" => 0, "disconnect_ensures" => 0 }

  after { set_header "x-after", "rack" }

  get "/export.csv" do
    session["who"] = "rack"
    stream("text/csv") do |out|
      STATS["runs"] += 1
      out << "a,b\n"
      out << ""
      out << "1,2\n"
    end
  end

  get "/params" do
    stream("text/plain") { |out| out << "n=#{params["n"]}\n" }
  end

  get "/etag.csv" do
    etag "r1"
    stream("text/csv") do |out|
      STATS["runs"] += 1
      out << "etag-body\n"
    end
  end

  get "/disconnect" do
    stream("text/plain") do |out|
      loop do
        out << "chunk\n"
      rescue StandardError
        raise "should not rescue StreamClosed"
      end
    ensure
      STATS["disconnect_ensures"] += 1
    end
  end
end

def env_for(method, path, extra = {}) = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => "" }.merge(extra)

Timeout.timeout(10) do
  # 1. Streaming body yields chunks, saves session before first byte, runs after filter
  status, headers, body = RackStreamApp.call(env_for("GET", "/export.csv"))
  raise "rack stream headers wrong: #{status} #{headers}" unless status == 200 &&
                                                                 headers["content-type"] == "text/csv" &&
                                                                 headers["content-length"].nil? &&
                                                                 headers["transfer-encoding"].nil? &&
                                                                 headers["x-after"] == "rack" &&
                                                                 headers["set-cookie"]&.include?("road.session=")
  raise "stream ran eagerly" unless RackStreamApp::STATS["runs"] == 0

  chunks = []
  body.each { |c| chunks << c }
  raise "chunks wrong: #{chunks.inspect}" unless chunks == ["a,b\n", "1,2\n"] && RackStreamApp::STATS["runs"] == 1

  puts "rack stream ok: chunks=#{chunks.size} cookie_saved=true"

  # The block reads its own request, after call has returned
  _, _, p_body = RackStreamApp.call(env_for("GET", "/params", "QUERY_STRING" => "n=5"))
  p_chunks = []
  p_body.each { |c| p_chunks << c }
  raise "params in stream wrong: #{p_chunks.inspect}" unless p_chunks == ["n=5\n"]

  puts "rack params in stream ok"

  # 2. HEAD skips stream block
  h_status, h_headers, h_body = RackStreamApp.call(env_for("HEAD", "/export.csv"))
  h_chunks = []
  h_body.each { |c| h_chunks << c }
  raise "HEAD wrong" unless h_status == 200 && h_headers["content-type"] == "text/csv" &&
                            h_chunks.empty? && RackStreamApp::STATS["runs"] == 1

  puts "rack HEAD ok: ran=false"

  # 3. ETag 304 skips stream block
  e_status, e_headers, e_body = RackStreamApp.call(env_for("GET", "/etag.csv", "HTTP_IF_NONE_MATCH" => '"r1"'))
  raise "etag 304 wrong" unless e_status == 304 && e_headers["etag"] == '"r1"' && e_body == [] && RackStreamApp::STATS["runs"] == 1

  puts "rack etag 304 ok: ran=false"

  # 4. Client disconnect (IOError in yield) stops producer via StreamClosed and runs ensure
  _, _, d_body = RackStreamApp.call(env_for("GET", "/disconnect"))
  seen = 0
  d_body.each do |_chunk|
    seen += 1
    raise Errno::EPIPE if seen == 2
  end
  raise "disconnect ensure wrong" unless seen == 2 && RackStreamApp::STATS["disconnect_ensures"] == 1

  puts "rack disconnect ok: chunks=#{seen} ensure=1"

  # 5. Road::Testing::Client refuses stream cleanly without leaking state
  client = Road::Testing::Client.new(RackStreamApp)
  begin
    client.get("/export.csv")
    raise "expected UnsupportedResponse"
  rescue Road::Testing::UnsupportedResponse => e
    raise "wrong message: #{e.message}" unless e.message.include?("streamed")
  end
  raise "stale stream state" unless client.get("/missing").status == 404

  puts "testing client stream refusal ok"
end
