# frozen_string_literal: true

# CRuby Rack probe for Road::Assets: verifies Rack::call returns identical status,
# headers (MIME, Cache-Control, ETag, Vary), streamed FileBody bytes, 304 Not Modified,
# HEAD, symlink/dotfile confinement, and API 404 separation.
require "fileutils"
require "tmpdir"
require_relative "../../lib/road"
require_relative "../../lib/road/assets"

Dir.mktmpdir("road-rack-assets") do |tmp|
  root = File.join(tmp, "dist")
  FileUtils.mkdir_p(File.join(root, "assets"))
  outside = File.join(tmp, "secret.txt")
  File.write(outside, "TOP_SECRET")
  File.write(File.join(root, "index.html"), "<!doctype html><html><body>RackBookstore</body></html>\n")
  File.write(File.join(root, "assets", "index-Ab12Cd34.js"), "console.log('rack');\n")
  File.write(File.join(root, ".env"), "SECRET=1")
  File.symlink(outside, File.join(root, "escape.txt"))

  app = Class.new(Road) do
    on "/items" do
      get "/:id(int)" do |id|
        halt 404, { error: "not_found" } if id != 1
        { id: 1, name: "Pen", quantity: 3 }
      end
      post "" do
        status 201
        { id: 2 }
      end
    end

    assets root, fallback: "index.html", exclude_fallback: ["/items"]
    not_found { { error: "not_found" } }
  end

  req = lambda do |label, method, path, headers = {}|
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => "" }
    headers.each { |k, v| env["HTTP_#{k.upcase.tr("-", "_")}"] = v }
    status, res_headers, body = app.call(env)
    chunks = +""
    body.each { |c| chunks << c }
    kept = %w[content-type content-length cache-control etag vary allow].filter_map do |k|
      "#{k}: #{res_headers[k]}" if res_headers.key?(k)
    end
    puts "#{label}: #{status} [#{kept.join(" | ")}] body=#{chunks.inspect}"
    res_headers["etag"]
  end

  index = File.join(root, "index.html")
  File.utime(0, Time.at(1, 100_000), index)
  etag = req.call("root", "GET", "/")
  req.call("root head", "HEAD", "/")
  req.call("root 304", "GET", "/", "If-None-Match" => etag)
  js_etag = req.call("js", "GET", "/assets/index-Ab12Cd34.js")
  req.call("js 304", "GET", "/assets/index-Ab12Cd34.js", "If-None-Match" => js_etag)
  req.call("spa html", "GET", "/shelf/1", "Accept" => "text/html")
  req.call("spa json", "GET", "/shelf/1", "Accept" => "application/json")
  req.call("api 404", "GET", "/items/99", "Accept" => "text/html")
  req.call("api 405", "GET", "/items", "Accept" => "text/html")
  req.call("post 404", "POST", "/shelf/1")
  req.call("dotfile", "GET", "/.env", "Accept" => "text/html")
  req.call("symlink", "GET", "/escape.txt", "Accept" => "text/html")

  File.write(index, File.read(index).sub("RackBookstore", "RackBookStore"))
  File.utime(0, Time.at(1, 200_000), index)
  req.call("same second edit", "GET", "/", "If-None-Match" => etag)
end
