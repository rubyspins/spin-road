# Action Cable JSON protocol parity probe (probes/cable_check.rb).
require_relative "../lib/road/server"
require_relative "../lib/road/cable"

REUSED = +""
LEFT = []

class RoomSubscription < Road::Cable::Subscription
  attr_reader :room_id

  def initialize(channel, room_id, handle = nil)
    super(channel, handle)
    @room_id = room_id
  end
end

class DemoCable < Road::Cable::Connection
  def initialize(token, ping_seconds: 0.1)
    super(ping_seconds: ping_seconds)
    @token = token
    @alive = true
  end

  private

  def connected
    socket.subscribe("control") do |msg|
      kind, arg = msg.split(":")
      case kind
      when "revoke" then @alive = false if arg == @token
      when "reset" then disconnect(reason: "remote", reconnect: true) if arg == @token
      when "kick" then kick_room(arg.to_i)
      end
    end
  end

  def alive? = @alive

  def kick_room(room_id)
    lost = subscriptions.select { |_id, sub| sub.is_a?(RoomSubscription) && sub.room_id == room_id }.keys
    lost.each { |id| reject(id) }
  end

  def subscribed(identifier, params)
    channel = params["channel"].to_s
    case channel
    when "RoomChannel"
      room_id = params["room_id"].to_i
      return nil if room_id <= 0

      handle = socket.subscribe("room:#{room_id}") { |msg| deliver(identifier, "html:#{msg}") }
      RoomSubscription.new(channel, room_id, handle)
    when "JsonChannel"
      handle = socket.subscribe("json") do |msg|
        deliver_json(identifier, msg)
        # The same String with something else in it is another message.
        %w[8 9].each { |later| deliver_json(identifier, REUSED.replace(later)) } if msg == "7"
      end
      Road::Cable::Subscription.new(channel, handle)
    when "HeartbeatChannel"
      Road::Cable::Subscription.new(channel)
    end
  end

  def perform(subscription, action, data)
    return unless subscription.channel == "RoomChannel"

    case action
    when "say" then Road.broadcast("room:#{subscription.room_id}", data["text"].to_s)
    when "echo" then deliver(subscription.identifier, { "echo" => data["text"].to_s })
    end
  end

  def unsubscribed(subscription)
    LEFT << subscription.channel
  end
end

class DefaultCable < Road::Cable::Connection
  def initialize
    super()
  end

  private

  def subscribed(_identifier, params)
    channel = params["channel"].to_s
    channel == "HeartbeatChannel" ? Road::Cable::Subscription.new(channel) : nil
  end
end

class CableApp < Road
  get("/up") { { ok: true } }
  get("/cable") { cable(DemoCable.new(query["token"].to_s, ping_seconds: 0.1), origin: "http://good.example") }
  get("/cable-multi") { cable(DefaultCable.new, origin: ["http://a.example", "http://b.example"]) }
  get("/cable-open") { cable(DemoCable.new("open", ping_seconds: 0)) }
  post("/broadcast") do
    Road.broadcast(query["ch"].to_s, query["msg"].to_s)
    { ok: true }
  end
  get("/left") { { items: LEFT } }
end

Road::Server.from_env(CableApp.handler).run
