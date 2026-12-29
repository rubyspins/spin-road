# road/bcrypt: digests made by has_secure_password in Rails 8.1 verify, also on several threads,
# and are replaced by Road's own; a wrong password never replaces one. bin/probe builds this with
# road build, since bcrypt brings C code.
require "road/threads"
require "road/bcrypt"

SECRET = "correct horse 馬"
LONG = "é" * 36 # 72 bytes, as many as Rails allows
RAILS = "$2a$12$82XkegkAQrkWX0ryGnFQ5OWOetCVALy.y7XWqC/cKwEnJB8aDnbTK"
RAILS_LONG = "$2a$12$vlEMlAcYV1z8EfnOKZfUjuPczYq0AETyVxumF1m0vdgUF7RGbZINy"
RAILS_FAST = "$2a$04$56nxNce6TlaHMuTHMiipH.VIbFx/wkcXb4fXKrlbGFp5EHDbM04La"

Road::Password.use(:pbkdf2, iterations: 1000) # quick digests, in this probe only

# What a sign-in does: the digest to keep.
def sign_in(password, stored)
  return stored unless Road::Password.verify(password, stored)

  Road::Password.needs_rehash?(stored) ? Road::Password.digest(password) : stored
end

puts "made by Rails: #{Road::Password.verify(SECRET, RAILS)}"
puts "72 bytes: #{Road::Password.verify(LONG, RAILS_LONG)}"
puts "71 bytes: #{Road::Password.verify(LONG.b[0, 71], RAILS_LONG)}"
puts "past 72 bytes nothing counts, as in Rails: #{Road::Password.verify("#{LONG}more", RAILS_LONG)}"
puts "wrong password: #{Road::Password.verify("correct horse", RAILS)}"

kept = sign_in("correct horse", RAILS_FAST)
puts "a wrong password keeps the digest: #{kept == RAILS_FAST}"
kept = sign_in(SECRET, RAILS_FAST)
puts "the right one replaces it: #{kept.start_with?("$pbkdf2-sha256$i=1000$")}"
puts "the new digest: right #{Road::Password.verify(SECRET, kept)}, wrong #{Road::Password.verify("correct horse", kept)}"
puts "and stays: #{sign_in(SECRET, kept) == kept}"

{
  "$2b$" => RAILS_FAST.sub("$2a$", "$2b$"),
  "$2y$" => RAILS_FAST.sub("$2a$", "$2y$"),
  "$2x$, a broken old variant" => RAILS_FAST.sub("$2a$", "$2x$"),
  "cost 3" => RAILS_FAST.sub("$04$", "$03$"),
  "cost 17" => RAILS_FAST.sub("$04$", "$17$"),
  "cut short" => RAILS_FAST[0, 59],
  "a line more" => "#{RAILS_FAST}\n",
  "broken text" => "#{RAILS_FAST[0, 59]}\xFF",
  "another scheme" => RAILS_FAST.sub("$2a$", "$5$"),
  "empty" => ""
}.each { |label, stored| puts "#{label}: #{Road::Password.verify(SECRET, stored)}" }

puts "a NUL and more text: #{Road::Password.verify("#{SECRET}\0more", RAILS_FAST)}"
puts "broken text as the password: #{Road::Password.verify("\xFF\xFE", RAILS_FAST)}"
puts "an empty password: #{Road::Password.verify("", RAILS_FAST)}"
puts "refuse: #{Road::Password.refuse(SECRET)}"

wrong = [0]
lock = Mutex.new
threads = (0...8).map do |i|
  Thread.new do
    20.times do |n|
      password = (i + n).even? ? SECRET : "guess #{i} #{n}"
      right = Road::Password.verify(password, RAILS_FAST)
      lock.synchronize { wrong[0] += 1 } if right != (password == SECRET)
    end
  end
end
threads.each(&:join)
puts "8 threads, 160 checks: #{wrong[0]} wrong answers"
