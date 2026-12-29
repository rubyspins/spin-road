# Road::Password (road/password): digests made on CRuby verify natively and back, wrong
# and malformed input never verifies, salts differ, costs are bounded, and
# needs_rehash? asks for a new digest below today's cost. Digests are random, so they
# print as their shape; the fixed ones below were made by CRuby.
require_relative "../../lib/road/password"

MADE_ON_CRUBY_FAST = "$pbkdf2-sha256$i=1000$MPU38FOsbmeaVDnMJ_8pJg$h0Tr7p_nqqX9M9WmZrS3duPxSbl_1V_mqnFJ8xXOQCI"
MADE_ON_CRUBY = "$pbkdf2-sha256$i=600000$S6lmHEySsvrbz_2jijmFLA$I-bOuqLaYCzzP4NK5W0HzRfiZ99aVJkGUl7PtdFlXmw"
SECRET = "correct horse 馬"

def shape(digest) = digest.gsub(/\$[A-Za-z0-9_-]{22}\$[A-Za-z0-9_-]{43}\z/, "$<salt>$<key>")

puts "made on CRuby, default cost: #{Road::Password.verify(SECRET, MADE_ON_CRUBY)}"
puts "made on CRuby, 1000: #{Road::Password.verify(SECRET, MADE_ON_CRUBY_FAST)}"
puts "fixed salt gives the CRuby string: #{Road::Password.format_digest(SECRET, Road::Password.parse(MADE_ON_CRUBY_FAST)[0],
  1000) == MADE_ON_CRUBY_FAST}"
puts "wrong password: #{Road::Password.verify("correct horse", MADE_ON_CRUBY_FAST)}"
puts "decomposed vs composed é: #{Road::Password.verify("é", Road::Password.digest("é", iterations: 1000))}"

fresh = Road::Password.digest(SECRET)
puts "fresh: #{shape(fresh)} verifies #{Road::Password.verify(SECRET, fresh)}"
other = Road::Password.digest(SECRET)
puts "two digests of one password differ: #{fresh != other}"
puts "needs_rehash? today's cost #{Road::Password.needs_rehash?(fresh)}, 1000 #{Road::Password.needs_rehash?(MADE_ON_CRUBY_FAST)}"

raise "would downgrade a stronger cost" if Road::Password.needs_rehash?(MADE_ON_CRUBY.sub("600000", "700000"))

legacy = "pbkdf2-sha256$120000$00112233445566778899aabbccddeeff$" + "ab" * 32
malformed = {
  "legacy Desk format" => legacy,
  "empty" => "",
  "nil" => nil,
  "another scheme" => MADE_ON_CRUBY_FAST.sub("pbkdf2-sha256", "pbkdf2-sha512"),
  "cost 11000000" => MADE_ON_CRUBY_FAST.sub("i=1000", "i=11000000"),
  "cost 999999999999" => MADE_ON_CRUBY_FAST.sub("i=1000", "i=999999999999"),
  "cost 0999" => MADE_ON_CRUBY_FAST.sub("i=1000", "i=0999"),
  "short key" => MADE_ON_CRUBY_FAST[0, MADE_ON_CRUBY_FAST.length - 4],
  "bad base64" => MADE_ON_CRUBY_FAST.sub("$h0Tr", "$h0T*"),
  "extra field" => "#{MADE_ON_CRUBY_FAST}$x",
  "very long" => "$pbkdf2-sha256$i=1000$#{"A" * 300}$x"
}
malformed.each do |label, stored|
  puts "#{label}: verify #{Road::Password.verify(SECRET, stored)}, needs_rehash? #{Road::Password.needs_rehash?(stored)}"
end

[["", 1000], ["x" * 4097, 1000], [SECRET, 999], [SECRET, 10_000_001]].each do |password, iterations|
  Road::Password.digest(password, iterations:)
  puts "digest #{password.bytesize} bytes at #{iterations}: accepted (unexpected)"
rescue ArgumentError => e
  puts "digest #{password.bytesize} bytes at #{iterations}: #{e.message}"
end
puts "verify an empty password: #{Road::Password.verify("", MADE_ON_CRUBY_FAST)}"
puts "refuse: #{[SECRET, "", "x" * 4097].map { |password| Road::Password.refuse(password) }}"
