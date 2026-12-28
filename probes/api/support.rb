# Shared by the probes/api/*.rb parity probes: one request through App.serve, printed
# as the status line, the headers worth checking and the body.
SHOWN_HEADERS = %w[allow location content-type content-length set-cookie x-trace x-route
                   x-frame-options x-content-type-options].freeze

def show(app, label, method, target, head = "", body = "")
  q = target.index("?")
  path = q ? target[0, q] : target
  query = q ? target[q + 1, target.length - q - 1] : ""
  raw = app.serve(method, path, query, head, body, +"")
  sep = raw.index("\r\n\r\n")
  lines = raw[0, sep].split("\r\n")
  kept = []
  lines.each_with_index do |line, i|
    next if i == 0

    name = line[0, line.index(":")]
    kept << line if SHOWN_HEADERS.include?(name)
  end
  puts "#{label}: #{lines[0]} [#{kept.join(" | ")}] #{raw[sep + 4, raw.bytesize - sep - 4]}"
end
