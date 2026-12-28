# How request heads are judged: well formed or not, and what they say about the body.
# CRuby answers a plain head without reading it line by line; native reads every byte. The
# same mangled heads go through both, so equal output means they agree.
require_relative "../../lib/road"
require_relative "../../lib/road/server"

LINES = ["Host: x", "Cookie: a=b", "Accept-Encoding: gzip", "Content-Length: 5", "content-length: 7", "Transfer-Encoding: chunked",
         "Expect: 100-continue", "expect: no", "X-Y:z", ": empty name", "no colon", " Lead: 1", "Sp ace: 1", "Accept: \t x", "Length : 3", ""].freeze
JUNK = ["\r", "\n", "\x00", "\x7f", ":", " ", "\t", "\x0b", "\r\n", "\r\r\n", "\n\n"].freeze

def verdict(head, version)
  framing = Road::Server.parse_framing(head, version)
  return framing.error.to_s unless framing.error.nil?

  "chunked=#{framing.chunked} length=#{framing.length} continue=#{framing.expect_continue}"
end

LINES.each { |line| puts "#{line.inspect}: #{verdict(line, "HTTP/1.1")}" }

# The same sequence on both runtimes, so not Random.
STATE = [20_241]
def pick(limit)
  STATE[0] = (STATE[0] * 1_103_515_245 + 12_345) % 2_147_483_648
  (STATE[0] / 65_536) % limit
end

counts = {}
sum = 0
20_000.times do |i|
  lines = []
  pick(6).times { lines << LINES[pick(LINES.length)] }
  head = lines.join("\r\n")
  if pick(2) == 1
    at = pick(head.bytesize + 1)
    head = head.byteslice(0, at).to_s + JUNK[pick(JUNK.length)] + head.byteslice(at, head.bytesize).to_s
  end
  answer = verdict(head, pick(4) == 0 ? "HTTP/1.0" : "HTTP/1.1")
  counts[answer] = (counts[answer] || 0) + 1
  answer.each_byte { |byte| sum = (sum * 31 + byte + i) % 1_000_000_007 }
end
counts.keys.sort.each { |answer| puts "#{answer}: #{counts[answer]}" }
puts "in order: #{sum}"
