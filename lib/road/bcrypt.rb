# frozen_string_literal: true

# Opt-in: signs people in with the bcrypt digests of has_secure_password, for accounts that come
# from a Rails app.
#
#   require "road/bcrypt"                          # after gem "bcrypt" in the Gemfile
#   Road::Password.verify(password, "$2a$12$...")  # => true or false
#   Road::Password.needs_rehash?("$2a$12$...")     # => true: store Road::Password.digest(password)
#
# Native builds take our port from the app's spin.toml; it is safe on several threads:
#
#   bcrypt = { git = "https://github.com/rubyspins/spinel-bcrypt.git" }
#
# While both kinds of digest are in use, every refusal does the work of both, so the time does not
# tell an account with an old digest from one with a new digest, or from none.
# bcrypt reads the first 72 bytes of a password, as in Rails. New digests cover all of it.
require "bcrypt"
require_relative "password"

class Road
  module Password
    BCRYPT_FORMAT = %r{\A\$2[aby]\$[01][0-9]\$[./A-Za-z0-9]{53}\z}
    BCRYPT_SETTING_BYTES = 29 # version, cost and salt
    BCRYPT_MIN_COST = 4
    BCRYPT_MAX_COST = 16 # Rails uses 12; each step doubles the time
    # What a refusal without an old digest works on: Rails' cost, and a salt that no digest needs.
    BCRYPT_REFUSAL = "$2a$12$RoadRefusesThisSaltxu."

    def self.verify_imported(password, stored)
      return false unless stored.b.match?(BCRYPT_FORMAT)

      cost = stored[4, 2].to_i
      return false if cost < BCRYPT_MIN_COST || cost > BCRYPT_MAX_COST

      # C reads a password up to its first NUL, so one with a NUL never matches.
      right = Road.secure_compare(bcrypt_hash(password, stored[0, BCRYPT_SETTING_BYTES]), stored) && !password.b.include?("\0")
      digest(password) unless right
      right
    end

    def self.imported_work(password)
      bcrypt_hash(password, BCRYPT_REFUSAL)
      nil
    end

    def self.bcrypt_hash(password, setting) = BCrypt::Engine.hash_secret(password.b.delete("\0"), setting)
  end
end
