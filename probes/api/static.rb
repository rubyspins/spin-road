# Static files: static "/assets", root serves regular files under root, never outside it.
require_relative "../../lib/road"
require_relative "support"

class StaticApp < Road
  static "/assets", "probes/static/public"
  static "/nocache", "probes/static/public/", cache_control: nil

  get "/assets/dynamic" do
    text "a fixed route under the prefix beats the static *file route"
  end
end

class RootStaticApp < Road
  static "/", "probes/static/public"

  on "/" do
    get "notes.txt" do
      text "app route wins over a file at the same path"
    end
  end
end

class EmptyPrefixStaticApp < Road
  static "", "probes/static/public"
end

def fetch(method, target) = show_response(method, target, StaticApp.serve(method, target, "", "", "", +""))

def show_response(method, target, raw)
  sep = raw.index("\r\n\r\n")
  head = raw[0, sep].split("\r\n")
  keep = head[1..].select { |l| l.start_with?("content-type:", "content-length:", "cache-control:") }
  body = raw.byteslice(sep + 4, raw.bytesize - sep - 4)
  shown = if body.bytes.any? do |b|
    b > 127 || (b < 32 && b != 10)
  end
            "#{body.bytesize} bytes, starts #{body.byteslice(0, 8).unpack1("H*")}"
          else
            body.inspect
          end
  puts "#{method} #{target}: #{head[0]} [#{keep.join(" | ")}] #{shown}"
end

fetch "GET", "/assets/app.css"
fetch "GET", "/assets/notes.txt"
fetch "GET", "/assets/img/dot.png"
fetch "HEAD", "/assets/app.css"
fetch "GET", "/assets/data.bin"
fetch "GET", "/nocache/app.css"
fetch "GET", "/assets/dynamic"
fetch "GET", "/assets/missing.css"
fetch "GET", "/assets/img"
fetch "GET", "/assets/.env"
fetch "GET", "/assets/../app.css"
fetch "GET", "/assets/img/../app.css"
fetch "GET", "/assets/./app.css"
fetch "GET", "/assets//app.css"
fetch "GET", "/assets/..%2fapp.css"
fetch "POST", "/assets/app.css"
show_response "GET", "/app.css", RootStaticApp.serve("GET", "/app.css", "", "", "", +"")
show_response "HEAD", "/app.css", RootStaticApp.serve("HEAD", "/app.css", "", "", "", +"")
show_response "GET", "/notes.txt", RootStaticApp.serve("GET", "/notes.txt", "", "", "", +"")
show_response "GET", "/img/dot.png", EmptyPrefixStaticApp.serve("GET", "/img/dot.png", "", "", "", +"")
puts "safe: #{Road.safe_path?("a/b.css")} #{Road.safe_path?("../x")} #{Road.safe_path?("a\\b")} #{Road.safe_path?("")} #{Road.safe_path?("a/.git/x")}"
