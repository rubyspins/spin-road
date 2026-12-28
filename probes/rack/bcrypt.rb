# CRuby only: with road/bcrypt, every refused sign-in does the same work, one PBKDF2 and one bcrypt
# at Rails' cost, so the time does not tell which kind of digest an account has, or whether there is one.
require_relative "../../lib/road/bcrypt"

WORK = []
PASSWORDS = ["wrong", "a\0b"].freeze
OpenSSL::KDF.singleton_class.prepend(Module.new do
  def pbkdf2_hmac(password, **options)
    WORK << "pbkdf2 #{options[:iterations]}"
    super
  end
end)
BCrypt::Engine.singleton_class.prepend(Module.new do
  def hash_secret(secret, setting, *)
    WORK << "bcrypt #{setting[4, 2]}"
    super
  end
end)

rails = "$2a$12$82XkegkAQrkWX0ryGnFQ5OWOetCVALy.y7XWqC/cKwEnJB8aDnbTK"
road = Road::Password.digest("correct horse 馬")
{
  "an old digest" => ->(password) { Road::Password.verify(password, rails) },
  "a new digest" => ->(password) { Road::Password.verify(password, road) },
  "no account" => ->(password) { Road::Password.refuse(password) }
}.each do |label, refused|
  PASSWORDS.each do |password|
    WORK.clear
    raise "#{label}: accepted #{password.inspect}" if refused.call(password)

    puts "#{label}, #{password.inspect}: #{WORK.sort.join(", ")}"
  end
end
