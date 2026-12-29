# Live Pages

Push updates to browsers without polling using Server-Sent Events, WebSockets, or Action Cable's JSON
protocol, and broadcast messages across worker processes.

```ruby
require "road"
require "road/events"

class LiveApp < Road
  get "/rooms/:id(int)/events" do |id|
    events do |socket|
      socket.subscribe("room:#{id}")
      socket.send_event("connected", event: "ready")
    end
  end

  post "/rooms/:id(int)/messages" do |id|
    body = params["body"].to_s.strip
    halt 422, "empty" if body.empty?
    Road.broadcast("room:#{id}", body, event: "message")
    status 204
  end
end
```

## Server-Sent Events

Require `road/events` (loaded automatically by `road/server`). `events(keep_alive: 15.0) { |socket| ... }`
opens a `text/event-stream` response without holding the worker, setting `cache-control: no-cache` and
`x-accel-buffering: no` by default (see [nginx buffering](operations.md#nginx-buffering)).

| Method | Effect |
| --- | --- |
| `socket.send_event(data, event: nil, id: nil)` | Writes an SSE event (multi-line `data` is split into `data:` lines) |
| `socket.retry(ms)` | Sends a `retry:` reconnect interval in milliseconds |
| `socket.comment(text = "")` | Writes an SSE comment (`: ...`) |
| `socket.subscribe(channel)` / `subscribe(channel) { \|msg\| ... }` | Receives `Road.broadcast` messages on `channel` |
| `socket.unsubscribe(channel_or_handle)` | Drops one block handle or every subscription on `channel` |
| `socket.every(seconds) { \|s\| ... }` | Runs a timer on the event loop (min `0.05` s; `0` stops it) |
| `socket.on_close { \|s\| ... }` | Runs once when the stream closes |
| `socket.last_event_id` | The client's `Last-Event-ID` request header, or `nil` |
| `socket.close`, `socket.closed?` | Ends the stream cleanly (writes final chunk on HTTP/1.1) |

The opening block can read the request (`params`, `header`, `session`). `every`, `on_close`, and broadcast
callbacks run outside any request, so capture what they need when the stream opens. `IDLE_TIMEOUT` does not
close SSE streams; instead, Road sends `: keep-alive` every `keep_alive:` seconds (`15.0` by default,
minimum `0.05`; pass `0` or `nil` to disable).

Under Rack, Road uses `rack.hijack` when available (one thread per stream, keeping Puma workers free) and
falls back to an enumerable streaming `RackBody` otherwise.

## WebSockets

Require `road/websocket` (loaded automatically by `road/server`). Upgrade a `GET` route by calling
`websocket(handler, protocols: nil)` after authorization:

```ruby
require "road"
require "road/websocket"

class RoomSocket
  def initialize(room_id)
    @room_id = room_id
  end

  def opened(socket)
    socket.subscribe("room:#{@room_id}")
  end

  def received(socket, data)
    Road.broadcast("room:#{@room_id}", data)
  end

  def closed(_socket)
  end
end

class Chat < Road
  get "/ws/:id(int)" do |id|
    websocket(RoomSocket.new(id), protocols: ["v2", "v1"])
  end
end
```

A handler receives `opened(socket)`, `received(socket, data)`, `closed(socket)`, and (when `socket.every` is
used) `tick(socket)`. Send text with `socket.send_text(str)`, binary frames with `socket.send_binary(str)`,
or pre-framed text shared across many sockets with `socket.send_shared(Road::WebSocket::Text.new(str))`.
Close with `socket.close(code)`. The server event loop owns masking, fragmentation, and ping/pong.

- **Subprotocols:** `protocols: ["v2", "v1"]` picks the first name offered by the client, sends it in
  `Sec-WebSocket-Protocol`, and exposes it as `socket.protocol`. With no match, the socket still opens with
  `socket.protocol == nil`. Names must be HTTP tokens.
- **Timers:** `socket.every(seconds)` calls `handler.tick(socket)` every `seconds` (at least `0.05` s) on
  the event loop until `socket.every(0)` or the socket closes. Use it to poll shared state.
- **Under Rack:** Road takes the socket through `rack.hijack` (supported by Puma) and runs the connection on
  its own thread. Frames, pings, `every`, and `Road.broadcast` behave as on the native server within that
  process. Under multi-worker Puma, processes do not share broadcasts, so poll shared state with `every`. A
  Rack server without `rack.hijack` answers `501` and logs why (never a `101` with nothing behind it).

## Broadcasting across workers

`socket.subscribe(channel)` and `Road.broadcast(channel, message, event: nil, id: nil)` deliver from any
route, any worker process, or the jobs process (`Server#every`) to every subscribed WebSocket (as a text
frame) and SSE stream (with optional `event:` and `id:`) in every worker.

- **Block hooks:** `socket.subscribe(channel) { |message| ... }` runs the block instead of forwarding
  `message` directly, so a connection can filter or build its own reply. It returns a handle:
  `socket.unsubscribe(handle)` removes that block, while `socket.unsubscribe(channel)` drops everything on
  `channel`. Closing the connection unsubscribes everything automatically. An error in one block is logged
  without stopping other subscribers. Because blocks run outside any request, read session values before
  subscribing.
- **Cross-process delivery:** between forked `Road::Server` workers, a broadcast travels as an AF_UNIX
  datagram per worker, split into pieces when over 2,000 bytes (`Road::Bus::MAX`). If a worker's 256 KiB
  inbox is full, that worker misses the message and the sender is not blocked.
- **Without `Road::Server`:** under Rack or in tests, broadcasts reach only the current process. In-memory
  state such as a room's member list always belongs to one worker.

## Action Cable

Require `road/cable` for Action Cable's JSON protocol (`actioncable-v1-json`) over `Road::WebSocket`. Mount
it with `cable(handler, origin: base_url)`: it negotiates `actioncable-v1-json` and halts with `403`
(`{"error":"cross_site"}`) when a request carries a non-matching `Origin` header (`origin:` accepts a
`String` or an `Array` of `String`s).

```ruby
require "road/cable"

class ChatCable < Road::Cable::Connection
  def subscribed(identifier, params)
    return nil unless params["channel"] == "ChatChannel"

    handle = socket.subscribe("chat") { |msg| deliver(identifier, msg) }
    Road::Cable::Subscription.new("ChatChannel", handle)
  end
end

class App < Road
  get "/cable" do
    cable(ChatCable.new, origin: "https://chat.example")
  end
end
```

Subclass `Road::Cable::Connection` and override only the hooks you need:

- `connected`: runs after `welcome` and the ping timer (`ping_seconds: 3` by default) are set up.
- `alive?`: checked on each ping tick; returning `false` sends `disconnect` (`reason: "unauthorized"`,
  `reconnect: false`) and closes with `1000`.
- `subscribed(identifier, params)`: called for a new `subscribe` command (up to `max_subscriptions:`,
  default `32`); return a `Road::Cable::Subscription` (or subclass, holding any `handle` so unsubscribe
  drops it) to confirm, or `nil` to reject. Repeated subscribes for the same identifier confirm again.
- `perform(subscription, action, data)`: called for a `message` command on an active subscription.
- `unsubscribed(subscription)`: called when a subscription is unsubscribed, rejected, or the socket closes.

Subclasses can use `socket`, `subscriptions`, `deliver(identifier, message)`,
`deliver_json(identifier, json)`, `reject(identifier)`, `unsubscribe(identifier)`, and
`disconnect(reason: "remote", reconnect: true)`.

## Limits and exceptions

- **WebSocket frames and idle timeout:** messages larger than `Road::WebSocket::MAX_MESSAGE` (4 MiB) close
  with `1009`; malformed frames close with `1002`; invalid UTF-8 text frames close with `1007`. Idle
  connections receive a ping after 30 s and close after 60 s. Calling `websocket` on a non-upgrade request
  halts with `400` (`{"error":"websocket_required"}`). Invalid subprotocol tokens raise `ArgumentError`.
- **Action Cable limits:** commands larger than `max_command:` (default 16 KiB) close with `1009`;
  malformed or non-Hash JSON closes with `1003`.
- **Broadcast limits:** channel, optional `event:`/`id:`, and `message` together cannot exceed
  `Road::Broadcast::MAX` (64 KiB) or `ArgumentError` is raised — send an ID and let subscribers fetch larger
  payloads. Newlines in `channel` and CR/LF (or NUL in `id`) also raise `ArgumentError`.
- **Event loop:** even with `road/threads` (`THREADS > 0`), WebSocket and SSE callbacks run on the worker's
  event loop, so keep them fast.

## Probes

`probes/events.rb`, `probes/events_check.rb`, `probes/rack/events.rb`, `probes/websocket.rb`,
`probes/websocket_check.rb`, `probes/api/websocket_subprotocols.rb`, `probes/rack/websocket.rb`,
`probes/broadcast.rb`, `probes/api/broadcast_hook.rb`, `probes/cable.rb`, `probes/cable_check.rb`,
`probes/rack/cable.rb`.
