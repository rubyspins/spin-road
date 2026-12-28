# cors: simple and preflight requests from allowed, unknown and absent origins, with
# a list of origins and with "*" plus credentials (the shape rack-cors had in the
# games backend: any origin echoed back, any header, cookies allowed).
require_relative "../../lib/road/cors"
require_relative "support"

class ListApp < Road
  cors origins: ["https://games.example.org", "https://games.example.com"],
    methods: %w[get post], headers: %w[content-type authorization],
    expose: ["x-total"], max_age: 3600
  default_headers "x-frame-options" => "DENY"

  get "/items" do
    text "items"
  end

  post "/items" do
    status 201
    text "made"
  end

  get "/boom" do
    raise ArgumentError, "boom"
  end
end

class AnyApp < Road
  cors origins: ["*"], credentials: true, max_age: nil

  get "/me" do
    text "me"
  end
end

class OpenApp < Road
  cors origins: ["*"]

  get "/" do
    text "open"
  end
end

CORS_HEADERS = %w[access-control-allow-origin access-control-allow-credentials
                  access-control-allow-methods access-control-allow-headers
                  access-control-max-age access-control-expose-headers vary].freeze

def show_cors(app, label, method, path, head = "")
  raw = app.serve(method, path, "", head, "", +"")
  sep = raw.index("\r\n\r\n")
  lines = raw[0, sep].split("\r\n")
  kept = []
  lines.each_with_index do |line, i|
    next if i == 0

    name = line[0, line.index(":")]
    kept << line if CORS_HEADERS.include?(name) || name == "x-frame-options"
  end
  puts "#{label}: #{lines[0]} [#{kept.join(" | ")}] #{raw[sep + 4, raw.bytesize - sep - 4]}"
end

GAMES = "Origin: https://games.example.org"
EVIL = "Origin: https://evil.example"
PREFLIGHT = "\r\nAccess-Control-Request-Method: POST\r\nAccess-Control-Request-Headers: content-type, x-custom"

show_cors(ListApp, "list GET no origin", "GET", "/items")
show_cors(ListApp, "list GET allowed", "GET", "/items", GAMES)
show_cors(ListApp, "list POST allowed", "POST", "/items", GAMES)
show_cors(ListApp, "list GET unknown origin", "GET", "/items", EVIL)
show_cors(ListApp, "list preflight allowed", "OPTIONS", "/items", GAMES + PREFLIGHT)
show_cors(ListApp, "list preflight unknown origin (405)", "OPTIONS", "/items", EVIL + PREFLIGHT)
show_cors(ListApp, "list OPTIONS without request method (405)", "OPTIONS", "/items", GAMES)
show_cors(ListApp, "list GET missing (404 keeps CORS)", "GET", "/missing", GAMES)
show_cors(ListApp, "list GET /boom (500 keeps CORS)", "GET", "/boom", GAMES)
show_cors(AnyApp, "any GET echoes origin", "GET", "/me", EVIL)
show_cors(AnyApp, "any preflight echoes headers", "OPTIONS", "/me", EVIL + PREFLIGHT)
show_cors(AnyApp, "any preflight without headers", "OPTIONS", "/me", EVIL + "\r\nAccess-Control-Request-Method: DELETE")
show_cors(OpenApp, "open GET star", "GET", "/", EVIL)
show_cors(OpenApp, "open preflight", "OPTIONS", "/", EVIL + PREFLIGHT)
status, headers, _parts = ListApp.call({ "REQUEST_METHOD" => "OPTIONS", "PATH_INFO" => "/items", "QUERY_STRING" => "",
                                        "HTTP_ORIGIN" => "https://games.example.com",
                                        "HTTP_ACCESS_CONTROL_REQUEST_METHOD" => "POST" })
puts "rack preflight: #{status} origin=#{headers["access-control-allow-origin"]} methods=#{headers["access-control-allow-methods"]}"
