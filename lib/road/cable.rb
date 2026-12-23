# frozen_string_literal: true

require "json"
require_relative "websocket"

class Road
  # Action Cable JSON protocol ("actioncable-v1-json") over Road::WebSocket.
  #
  #   require "road/cable"
  #
  #   class ChatCable < Road::Cable::Connection
  #     def subscribed(identifier, params)
  #       return nil unless params["channel"] == "ChatChannel"
  #       handle = socket.subscribe("chat") { |msg| deliver(identifier, msg) }
  #       Road::Cable::Subscription.new("ChatChannel", handle)
  #     end
  #   end
  #
  #   class App < Road
  #     get("/cable") { cable(ChatCable.new, origin: "https://chat.example") }
  #   end
  module Cable
    PROTOCOL = "actioncable-v1-json"
    PING_SECONDS = 3
    MAX_COMMAND = 16 * 1024
    MAX_SUBSCRIPTIONS = 32

    def self.origin_allowed?(sent, allowed)
      return true if sent.empty?
      return allowed.include?(sent) if allowed.is_a?(Array)

      sent == allowed
    end

    # One active subscription on a Connection. Subclass to hold per-channel state;
    # set handle to the value returned by socket.subscribe(channel) { ... } so
    # unsubscribe drops it automatically.
    class Subscription
      attr_reader :channel
      attr_accessor :handle, :identifier

      def initialize(channel, handle = nil)
        @channel = channel
        @handle = handle
        @identifier = nil
      end
    end

    # The last message a thread sent, framed. Copies, as an app may change its Strings.
    Sent = Struct.new(:identifier, :json, :text)

    # Base WebSocket handler speaking Action Cable's JSON protocol.
    # Subclasses override connected, alive?, subscribed, perform and unsubscribed.
    class Connection
      PROTOCOL = Cable::PROTOCOL
      PING_SECONDS = Cable::PING_SECONDS
      MAX_COMMAND = Cable::MAX_COMMAND
      MAX_SUBSCRIPTIONS = Cable::MAX_SUBSCRIPTIONS

      attr_reader :socket, :subscriptions

      def initialize(ping_seconds: PING_SECONDS, max_command: MAX_COMMAND, max_subscriptions: MAX_SUBSCRIPTIONS)
        @ping_seconds = ping_seconds
        @max_command = max_command
        @max_subscriptions = max_subscriptions
        @socket = nil
        @subscriptions = {}
      end

      def opened(socket)
        @socket = socket
        socket.send_text(JSON.generate({ "type" => "welcome" }))
        socket.every(@ping_seconds) if @ping_seconds > 0
        connected
      end

      def tick(socket)
        @socket = socket
        unless alive?
          disconnect(reason: "unauthorized", reconnect: false) unless socket.closed?
          return
        end

        socket.send_text(JSON.generate({ "type" => "ping", "message" => Time.now.to_i }))
      end

      def received(socket, data)
        @socket = socket
        return socket.close(1009) if data.bytesize > @max_command

        packet = JSON.parse(data)
        return socket.close(1003) unless packet.is_a?(Hash)

        identifier = packet["identifier"].to_s
        case packet["command"].to_s
        when "subscribe" then subscribe(identifier)
        when "unsubscribe" then unsubscribe(identifier)
        when "message" then dispatch_message(identifier, packet["data"].to_s)
        end
      rescue JSON::ParserError
        socket.close(1003)
      end

      def closed(socket)
        @socket = socket
        subs = @subscriptions.values
        @subscriptions.clear
        subs.each { |subscription| unsubscribed(subscription) }
      end

      private

      # Called after welcome and the ping timer are set up.
      def connected = nil

      # Checked on every ping tick. Returning false disconnects with reason "unauthorized"
      # and reconnect: false (unless the hook already closed the socket).
      def alive? = true

      # Called for a new subscribe command with the raw identifier and its parsed Hash.
      # Return a Subscription (already listening on any stream) to confirm, or nil to reject.
      def subscribed(_identifier, _params) = nil

      # Called for a message command on an active subscription.
      def perform(_subscription, _action, _data) = nil

      # Called when a subscription is unsubscribed, rejected or the socket closes.
      def unsubscribed(_subscription) = nil

      def subscribe(identifier)
        return answer(identifier, "confirm_subscription") if @subscriptions.key?(identifier)
        return answer(identifier, "reject_subscription") if @subscriptions.length >= @max_subscriptions

        params = JSON.parse(identifier)
        return answer(identifier, "reject_subscription") unless params.is_a?(Hash)

        subscription = subscribed(identifier, params)
        return answer(identifier, "reject_subscription") if subscription.nil?

        subscription.identifier = identifier
        @subscriptions[identifier] = subscription
        answer(identifier, "confirm_subscription")
      end

      def unsubscribe(identifier)
        subscription = @subscriptions.delete(identifier)
        return if subscription.nil?

        @socket.unsubscribe(subscription.handle) unless subscription.handle.nil?
        unsubscribed(subscription)
      end

      def reject(identifier)
        unsubscribe(identifier)
        answer(identifier, "reject_subscription")
      end

      def dispatch_message(identifier, data)
        subscription = @subscriptions[identifier]
        return if subscription.nil?

        params = JSON.parse(data)
        return unless params.is_a?(Hash)

        perform(subscription, params["action"].to_s, params)
      end

      def disconnect(reason: "remote", reconnect: true)
        @socket.send_text(JSON.generate({ "type" => "disconnect", "reason" => reason, "reconnect" => reconnect }))
        @socket.close(1000)
      end

      def answer(identifier, type)
        @socket.send_text(JSON.generate({ "identifier" => identifier, "type" => type }))
      end

      def deliver(identifier, message)
        deliver_json(identifier, JSON.generate(message))
      end

      # A message to many listeners comes here once for each. Those with the same identifier,
      # as everyone in a room has, get the same bytes, so they share one frame.
      def deliver_json(identifier, json)
        last = Thread.current[:road_cable_sent]
        unless last && last.json == json && last.identifier == identifier
          text = WebSocket::Text.new(%({"identifier":#{JSON.generate(identifier)},"message":#{json}}))
          last = Sent.new(identifier.dup, json.dup, text)
          Thread.current[:road_cable_sent] = last
        end
        @socket.send_shared(last.text)
      end
    end
  end

  # Upgrades a GET route to an Action Cable WebSocket ("actioncable-v1-json").
  # When origin: (a String or Array of allowed Origins) is given, a request carrying a
  # non-matching Origin header is halted with 403.
  def self.cable(handler, origin: nil)
    unless origin.nil?
      sent = req.header("origin").to_s
      halt(403, { error: "cross_site" }) unless Cable.origin_allowed?(sent, origin)
    end
    websocket(handler, protocols: [Cable::PROTOCOL])
  end
end
