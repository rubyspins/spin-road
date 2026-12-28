# frozen_string_literal: true

# Parity probe for Road::Assets: path confinement (traversal, dotfiles, percent-escapes,
# symlinks outside root, excluded .map), MIME types, immutable fingerprinted URLs,
# revalidatable HTML (ETag + 304 + HEAD), SPA fallback with Accept negotiation, and
# separation from API 404/405 responses. Identical on CRuby and Spinel.
require_relative "../../lib/road"
require_relative "../../lib/road/assets"

def rm_tree(dir)
  return unless File.exist?(dir) || File.symlink?(dir)

  if File.symlink?(dir) || !File.directory?(dir)
    File.delete(dir)
    return
  end
  Dir.children(dir).each { |child| rm_tree("#{dir}/#{child}") }
  Dir.rmdir(dir)
end

BASE = "build/assets-probe-#{Process.pid}"
ROOT_DIR = "#{BASE}/dist"
OUTSIDE_FILE = "#{BASE}/secret.txt"
rm_tree(BASE)
Dir.mkdir("build") unless Dir.exist?("build")
Dir.mkdir(BASE)
Dir.mkdir(ROOT_DIR)
Dir.mkdir("#{ROOT_DIR}/assets")
File.write(OUTSIDE_FILE, "TOP_SECRET")
File.write("#{ROOT_DIR}/index.html", "<!doctype html><html><body>Bookstore</body></html>\n")
File.write("#{ROOT_DIR}/favicon.ico", "ICO")
File.write("#{ROOT_DIR}/assets/index-Ab12Cd34.js", "console.log('ok');\n")
File.write("#{ROOT_DIR}/assets/index-Xy90Za12.css", "body{color:#111}\n")
File.write("#{ROOT_DIR}/assets/plain.js", "console.log('plain');\n")
File.write("#{ROOT_DIR}/assets/index-Ab12Cd34.js.map", "{\"version\":3}")
File.write("#{ROOT_DIR}/.env", "SECRET=1")
File.symlink(File.expand_path(OUTSIDE_FILE), "#{ROOT_DIR}/escape.txt")

class AssetsProbeApp < Road
  default_headers "x-content-type-options" => "nosniff"

  on "/items" do
    get "/:id(int)" do |id|
      halt 404, { error: "not_found" } if id != 1
      { id: 1, name: "Pen", quantity: 3 }
    end

    post "" do
      status 201
      { id: 2, name: "Ink", quantity: 1 }
    end
  end

  assets ROOT_DIR, fallback: "index.html", exclude_fallback: ["/items", "/api"]

  not_found { { error: "not_found" } }
end

def call_app(label, method, target, head = "")
  raw = AssetsProbeApp.serve(method, target, "", head, "", +"")
  sep = raw.index("\r\n\r\n")
  lines = raw[0, sep].split("\r\n")
  keep = lines[1..].select do |l|
    l.start_with?("content-type:", "content-length:", "cache-control:", "etag:", "vary:", "allow:", "x-content-type-options:")
  end
  file = AssetsProbeApp.handler.file_to_send
  body = file ? File.binread(file) : raw.byteslice(sep + 4, raw.bytesize - sep - 4)
  puts "#{label}: #{lines[0]} [#{keep.join(" | ")}] file=#{!file.nil?} body=#{body.inspect}"
  etag_line = lines[1..].find { |l| l.start_with?("etag: ") }
  etag_line ? etag_line.delete_prefix("etag: ") : nil
end

begin
  index_etag = call_app("root", "GET", "/")
  call_app("root head", "HEAD", "/")
  call_app("root 304", "GET", "/", "If-None-Match: #{index_etag}\r\n")
  call_app("root miss etag", "GET", "/", "If-None-Match: \"wrong\"\r\n")

  js_etag = call_app("fingerprinted js", "GET", "/assets/index-Ab12Cd34.js")
  call_app("fingerprinted js 304", "GET", "/assets/index-Ab12Cd34.js", "If-None-Match: #{js_etag}\r\n")
  call_app("fingerprinted css", "GET", "/assets/index-Xy90Za12.css")
  call_app("unhashed js", "GET", "/assets/plain.js")
  call_app("favicon", "GET", "/favicon.ico")

  # SPA fallback vs API and asset 404 separation
  call_app("spa nav html", "GET", "/books/recent", "Accept: text/html,application/xhtml+xml,*/*;q=0.8\r\n")
  call_app("spa nav html 304", "GET", "/books/recent", "Accept: text/html\r\nIf-None-Match: #{index_etag}\r\n")
  call_app("spa nav json", "GET", "/books/recent", "Accept: application/json\r\n")
  call_app("spa nav curl", "GET", "/books/recent", "Accept: */*\r\n")
  call_app("spa nav q0", "GET", "/books/recent", "Accept: text/html;q=0,application/json\r\n")
  call_app("api ok", "GET", "/items/1")
  call_app("api 404 html accept", "GET", "/items/99", "Accept: text/html\r\n")
  call_app("api non-int 404", "GET", "/items/abc", "Accept: text/html\r\n")
  call_app("api prefix 404", "GET", "/api/missing", "Accept: text/html\r\n")
  call_app("api 405", "GET", "/items", "Accept: text/html\r\n")
  call_app("post unknown 404", "POST", "/books/recent")
  call_app("missing asset html accept", "GET", "/assets/missing.js", "Accept: text/html\r\n")
  call_app("missing ext html accept", "GET", "/missing.json", "Accept: text/html\r\n")

  # Security: confinement, dotfiles, percent-escapes, symlinks, sourcemaps
  call_app("dotfile", "GET", "/.env", "Accept: text/html\r\n")
  call_app("dotfile encoded", "GET", "/%2eenv", "Accept: text/html\r\n")
  call_app("traversal", "GET", "/../secret.txt", "Accept: text/html\r\n")
  call_app("traversal encoded", "GET", "/assets/..%2f..%2fsecret.txt", "Accept: text/html\r\n")
  call_app("symlink escape", "GET", "/escape.txt", "Accept: text/html\r\n")
  call_app("sourcemap excluded", "GET", "/assets/index-Ab12Cd34.js.map")
ensure
  rm_tree(BASE)
end
