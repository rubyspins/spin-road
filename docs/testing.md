# Testing

Exercise your app's routes in process on CRuby and in a native Spinel build with `road/testing`, without
opening a socket.

```ruby
require "road/testing"

class Notes < Road
  NOTES = []

  post "/notes" do
    note = json_body.fetch("note")
    NOTES << note
    status 201
    { "note" => note }
  end

  get "/notes" do
    { "notes" => NOTES }
  end
end

client = Road::Testing::Client.new(Notes)
created = client.request("POST", "/notes",
                         headers: { "Content-Type" => "application/json" },
                         body: '{"note":"Check the migration"}')
listed = client.get("/notes")

raise "expected to create the note" unless created.status == 201
raise "expected the note in the list" unless listed.body == '{"notes":["Check the migration"]}'.b
```

## Making requests

`Road::Testing::Client.new(App)` calls `App.serve` directly:

- `client.get(target, headers: {}, remote_addr: "127.0.0.1")`
- `client.request(method, target, headers: {}, body: "", remote_addr: "127.0.0.1")`

Pass an uppercase HTTP verb, a path with an optional query string (for example `"/posts?page=2"`), and
`String` header names and values. Supply a `Cookie` header explicitly when a request needs one. Use
`remote_addr:` to test `client_ip`, `rate_limit`, or `request_ids trust_proxy:`. Redirects are returned as
responses rather than followed.

## Inspecting responses

Each call returns an independent `Road::Testing::Result`:

| Method | Returns |
| --- | --- |
| `result.status` | HTTP status code as an `Integer` |
| `result.body` | Raw response bytes as a `String` |
| `result.header(name)` | First header value matching `name` (case-insensitive), or `nil` |
| `result.header_values(name)` | All values for `name` in wire order, or `[]` (repeated headers such as `Set-Cookie` stay separate) |

## Running on both runtimes

In an app created by `road new`, run `bundle exec road test` to execute your tests on CRuby, compile the
native binary, and run the same tests natively (see [`road test`](road-cli.md#road-test)).

For a standalone script or probe, run it under CRuby and compile the same file with Spinel's
`--strict-require` flag. To keep test output deterministic across runs, inject clocks or generators where
supported: `log_requests { clock }`, `request_ids { next_id }`, `rate_limits(clock:)`, and
`Road::ManualClock` for [sessions](sessions.md#signed-cookie-lifetime).

## Limits and exceptions

- Because the client runs in process without a live socket, streamed file responses (`send_file`, `static`),
  `stream` responses, `events` streams, and `101` protocol upgrades (`websocket`, `cable`) raise
  `Road::Testing::UnsupportedResponse`. Test those against a running `Road::Server` or Rack server.
- Header names or values containing CR or LF raise `ArgumentError`.

## Probes

See [the test client probe](../probes/api/test_client.rb) for query decoding, explicit cookies, `HEAD`, and
method errors.
