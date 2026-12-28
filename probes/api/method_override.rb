# Parity probe for opt-in method_override: urlencoded + multipart POST -> PUT/PATCH/DELETE,
# filters/logs/request_method visibility, query/GET/unknown/non-form refusals, and body limits.
require_relative "../../lib/road"
require_relative "support"

class DefaultApp < Road
  delete("/items/:id") { |id| text "deleted #{id}" }
end

class OverrideApp < Road
  UNSAFE = %w[POST PUT PATCH DELETE].freeze

  method_override
  tick = 0.0
  log_requests { tick += 0.001 }

  before do
    site = header("sec-fetch-site").to_s
    halt 422, "cross_site #{request_method}" if UNSAFE.include?(request_method) && !["", "same-origin", "same-site"].include?(site)
    set_header("x-trace", "before:#{request_method}")
  end

  after do
    set_header("x-route", "after:#{request_method}")
  end

  get("/items/:id") { |id| text "get #{id} #{request_method}" }
  post("/items/:id") { |id| text "post #{id} #{request_method}" }
  put("/items/:id", max_body: 40) { |id| text "put #{id} #{request_method} name=#{form["name"]}" }
  patch("/items/:id", max_body: 400) do |id|
    up = upload("file")
    extra = up ? " file=#{up.filename}:#{up.data}" : ""
    text "patch #{id} #{request_method} name=#{form["name"]}#{extra}"
  end
  delete("/items/:id", max_body: 25) { |id| text "delete #{id} #{request_method}" }

  post("/only-post") { text "only-post #{request_method}" }
  delete("/only-delete/:id") { |id| text "only-delete #{id}" }

  put("/uploads/:id", max_body: 100_000) { |id| text "upload-put #{id} bytes=#{req.body.bytesize}" }
  delete("/uploads/:id") { |id| text "upload-delete #{id}" }
end

FORM = "content-type: application/x-www-form-urlencoded\r\n"
JSON_HEAD = "content-type: application/json\r\n"
CROSS = "#{FORM}sec-fetch-site: cross-site\r\n"

# 1. Off by default: DefaultApp refuses POST with _method=delete (405).
show DefaultApp, "default off", "POST", "/items/1", FORM, "_method=delete"

# 2. Urlencoded PUT, PATCH, DELETE (lowercase and uppercase), visible to filters and logs.
show OverrideApp, "urlencoded put", "POST", "/items/1", FORM, "_method=put&name=desk"
show OverrideApp, "urlencoded patch", "POST", "/items/2", FORM, "_method=PATCH&name=chair"
show OverrideApp, "urlencoded delete", "POST", "/items/3", FORM, "_method=delete"
show OverrideApp, "delete-only route", "POST", "/only-delete/9", FORM, "_method=DELETE"

# 3. Cross-site before filter sees overridden method (and blocks _method=get as POST).
show OverrideApp, "cross-site delete", "POST", "/items/3", CROSS, "_method=delete"
show OverrideApp, "cross-site unknown get", "POST", "/items/3", CROSS, "_method=get"

# 4. Multipart POST with _method=patch, text field and file upload.
boundary = "RoadOverrideBoundary"
mp_head = "content-type: multipart/form-data; boundary=#{boundary}\r\n"
mp_body = "--#{boundary}\r\n" \
          "content-disposition: form-data; name=\"_method\"\r\n\r\n" \
          "patch\r\n" \
          "--#{boundary}\r\n" \
          "content-disposition: form-data; name=\"name\"\r\n\r\n" \
          "table\r\n" \
          "--#{boundary}\r\n" \
          "content-disposition: form-data; name=\"file\"; filename=\"note.txt\"\r\n" \
          "content-type: text/plain\r\n\r\n" \
          "hello\r\n" \
          "--#{boundary}--\r\n"
show OverrideApp, "multipart patch", "POST", "/items/4", mp_head, mp_body

# 5. Refused overrides: unknown method, GET with _method, query string _method, JSON body.
show OverrideApp, "unknown method on post", "POST", "/items/5", FORM, "_method=trace"
show OverrideApp, "unknown method on delete-only", "POST", "/only-delete/5", FORM, "_method=bogus"
show OverrideApp, "invalid utf-8", "POST", "/items/5", FORM, "_method=%FF"
show OverrideApp, "invalid utf-8 suffix", "POST", "/items/5", FORM, "_method=delete%FF"
show OverrideApp, "no route to override", "POST", "/only-post", FORM, "_method=delete"
show OverrideApp, "empty method", "POST", "/items/5", FORM, "_method="
show OverrideApp, "multipart without boundary", "POST", "/items/5", "content-type: multipart/form-data\r\n", "x"
show OverrideApp, "get with query _method", "GET", "/items/6?_method=delete"
show OverrideApp, "get with form body _method", "GET", "/items/6", FORM, "_method=delete"
show OverrideApp, "post with query _method only", "POST", "/only-delete/6?_method=delete", FORM, "name=x"
show OverrideApp, "post json _method", "POST", "/only-delete/6", JSON_HEAD, '{"_method":"DELETE"}'

# 6. Pre-read body_limit and route_exists? across candidate routes.
puts "body_limit items (default 64): #{OverrideApp.handler.body_limit("POST", "/items/1", 64)}"
puts "body_limit only-delete (default 64): #{OverrideApp.handler.body_limit("POST", "/only-delete/1", 64)}"
puts "body_limit uploads (default 64): #{OverrideApp.handler.body_limit("POST", "/uploads/1", 64)}"
puts "body_limit uploads (rack -1): #{OverrideApp.handler.body_limit("POST", "/uploads/1")}"
puts "body_limit default-off: #{DefaultApp.handler.body_limit("POST", "/items/1", 64)}"
puts "route_exists only-delete override: #{OverrideApp.handler.route_exists?("POST", "/only-delete/1")}"
puts "route_exists only-delete off: #{DefaultApp.handler.route_exists?("POST", "/items/1")}"

# 7. Final route max_body enforcement (413 before filters and logs).
show OverrideApp, "put within 40b", "POST", "/items/7", FORM, "_method=put&name=#{"a" * 15}"
show OverrideApp, "delete over 25b", "POST", "/items/7", FORM, "_method=delete&pad=#{"x" * 20}"
show OverrideApp, "put over 40b", "POST", "/items/7", FORM, "_method=put&name=#{"a" * 30}"

# 8. Server default max_body enforced on overridden route that declares no explicit max_body.
OverrideApp.handler.server_max_body = 64
show OverrideApp, "upload put 100b ok", "POST", "/uploads/1", FORM, "_method=put&pad=#{"z" * 84}"
show OverrideApp, "upload delete 100b 413", "POST", "/uploads/1", FORM, "_method=delete&pad=#{"z" * 81}"
OverrideApp.handler.server_max_body = -1
