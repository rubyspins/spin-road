# frozen_string_literal: true

# Road::Broadcast splitting a large message between processes, and what a lost piece does.
require_relative "support"
require_relative "../../lib/road/broadcast"

class PieceListener
  attr_reader :heard

  def initialize = @heard = []
  def closed? = false

  def deliver_broadcast(message, event = nil, id = nil)
    @heard << [message.bytesize, message.encoding.to_s, message.valid_encoding?, event, id]
    true
  end
end

sender = Road::Broadcast.new
sender.join([-1], 0) # one worker, itself: nothing is sent, but messages are split as for others
receiver = Road::Broadcast.new
listener = PieceListener.new
receiver.subscribe("room", listener)

small = sender.split("0room\nhi".b)
puts "small: #{small.length} piece, #{small.first}"
packet = "0room\n".b + ("雪" * 3000).b
pieces = sender.split(packet)
puts "large: #{pieces.length} pieces, none over a datagram: #{pieces.all? { |p| p.bytesize <= Road::Bus::MAX }}"
pieces.each { |piece| receiver.receive(piece) }
puts "heard #{listener.heard.last.inspect}"

# Two senders' pieces mixed together.
one = sender.split("1room\nevent\nid\n".b + ("a" * 5000).b)
two = sender.split("0room\n".b + ("b" * 5000).b)
one.zip(two).each do |a, b|
  receiver.receive(a)
  receiver.receive(b)
end
puts "mixed: #{listener.heard.last(2).inspect}"

# A lost piece loses its message only, and does not stay forever.
100.times { sender.split(packet).drop(1).each { |piece| receiver.receive(piece) } }
before = listener.heard.length
sender.split(packet).each { |piece| receiver.receive(piece) }
puts "after 100 broken messages: #{listener.heard.length - before} more heard, #{receiver.instance_variable_get(:@unfinished).length <= Road::Broadcast::UNFINISHED} bounded"
begin
  sender.publish("room", "x" * 70_000)
rescue ArgumentError => e
  puts "over the limit: #{e.message}"
end
