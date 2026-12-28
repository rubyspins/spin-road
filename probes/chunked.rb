# Server under test for probes/chunked_check.rb: exercises chunked request bodies,
# strict anti-smuggling rejections, Expect: 100-continue, and spooling over real HTTP.
require_relative "../lib/road"
require_relative "../lib/road/server"

$smuggled = 0

class ChunkedApp < Road
  get "/ping" do
    text "pong"
  end

  get "/smuggled" do
    $smuggled += 1
    text "smuggled"
  end

  get "/smuggled-count" do
    { smuggled: $smuggled }
  end

  post "/echo" do
    { bytes: body.bytesize, body: body.bytesize <= 64 ? body : body.byteslice(0, 8) }
  end

  post "/json" do
    data = json_body
    { name: data["name"], count: data["count"] }
  end

  post "/json-block" do
    data = json_body { halt 400, { error: "invalid JSON", bytes: body.bytesize } }
    { name: data["name"], chars: data["name"].length, encoding: data["name"].encoding.to_s }
  end

  post "/headers" do
    { real: header("x-real"), trailer: header("x-trailer"), bytes: body.bytesize }
  end

  post "/upload", max_body: 65_536 do
    file = upload("file")
    halt 400, "no file" unless file
    spooled = !Road::CURRENT.req.body_path.nil?
    held = file.path ? "" : file.data
    source = Road::Chunks.new(held, file.path)
    sum = 0
    while (chunk = source.read)
      chunk.each_byte { |b| sum = (sum + b) % 4_294_967_296 }
    end
    { filename: file.filename, size: file.size, note: form["note"], spooled:, sum: }
  end

  post "/limited", max_body: 3000 do
    { bytes: body.bytesize }
  end

  post "/big", max_body: 65_536 do
    spooled = Road::CURRENT.req.body_path
    { bytes: spooled ? File.size(spooled) : body.bytesize, spooled: !spooled.nil? }
  end
end

Road::Server.from_env(ChunkedApp.handler).run
