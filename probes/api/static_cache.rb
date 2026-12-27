# cached_static: files read once and answered from memory, gzipped for clients that
# take gzip when that makes them smaller; Range requests, big files and a full cache go
# to disk; the same paths as static are 404s.
require_relative "../../lib/road/static_cache"
require_relative "support"

ROOT = "build/static-cache-probe"
Dir.mkdir("build") unless File.directory?("build")
Dir.mkdir(ROOT) unless File.directory?(ROOT)
Dir.mkdir("#{ROOT}/img") unless File.directory?("#{ROOT}/img")
CSS = "#{ROOT}/app-0f3a9c2e.css"
File.write(CSS, ".room { color: red; }\n" * 40)
noise = +""
seed = 7
300.times do
  seed = (seed * 1103515245 + 12345) & 0x7fffffff
  noise << ((seed >> 16) & 0xff).chr
end
File.binwrite("#{ROOT}/img/dot-77aa00ff.png", noise)
File.write("#{ROOT}/.env", "SECRET=1")
File.write("#{ROOT}/big.bin", "b" * (Road::StaticCache::MAX_FILE_BYTES + 1))

puts "mp3: #{Road.content_type_for("bell-1a2b3c4d.mp3")}"

class CachedApp < Road
  ASSETS = cached_static "/assets", ROOT
  SMALL = cached_static "/small", ROOT, entries: 1, cache_control: "public, max-age=60"
  OFF = cached_static "/off", ROOT, megabytes: 0
  cached_static "/", ROOT
end

KEPT = ["cache-control", "content-type", "content-length", "content-encoding", "vary", "content-range"].freeze

def fetch(label, method, target, head = "")
  raw = CachedApp.serve(method, target, "", head, "", +"")
  sep = raw.index("\r\n\r\n")
  lines = raw[0, sep].split("\r\n")
  kept = lines.drop(1).select { |line| KEPT.include?(line[0, line.index(":")]) }
  body = raw.byteslice(sep + 4, raw.bytesize - sep - 4)
  sum = 0
  body.each_byte { |b| sum = (sum * 31 + b) & 0xffffff }
  puts "#{label}: #{lines[0]} [#{kept.join(" | ")}] #{body.bytesize} bytes sum=#{sum}"
end

GZIP = "accept-encoding: gzip, deflate\r\n"

fetch "gzip", "GET", "/assets/app-0f3a9c2e.css", GZIP
fetch "identity", "GET", "/assets/app-0f3a9c2e.css"
fetch "gzip;q=0", "GET", "/assets/app-0f3a9c2e.css", "accept-encoding: gzip;q=0\r\n"
fetch "head", "HEAD", "/assets/app-0f3a9c2e.css", GZIP
fetch "not smaller gzipped", "GET", "/assets/img/dot-77aa00ff.png", GZIP
File.write(CSS, "changed\n")
fetch "kept after the file changed", "GET", "/assets/app-0f3a9c2e.css"
fetch "range from disk", "GET", "/assets/app-0f3a9c2e.css", "range: bytes=0-3\r\n"
fetch "big file from disk", "GET", "/assets/big.bin", GZIP
puts "kept: #{CachedApp::ASSETS.count} files, #{CachedApp::ASSETS.bytes} bytes"

fetch "missing", "GET", "/assets/missing.css"
fetch "directory", "GET", "/assets/img"
fetch "dotfile", "GET", "/assets/.env"
fetch "dot dot", "GET", "/assets/img/../app-0f3a9c2e.css"
fetch "post", "POST", "/assets/app-0f3a9c2e.css"

fetch "small first", "GET", "/small/app-0f3a9c2e.css"
fetch "small second", "GET", "/small/img/dot-77aa00ff.png"
puts "small kept: #{CachedApp::SMALL.count} files, #{CachedApp::SMALL.bytes} bytes"
fetch "off", "GET", "/off/app-0f3a9c2e.css", GZIP
fetch "root", "GET", "/app-0f3a9c2e.css"
puts "off kept: #{CachedApp::OFF.count} files"

begin
  Road::StaticCache.new(ROOT, 1, 0)
rescue ArgumentError => e
  puts "refused: #{e.message}"
end
