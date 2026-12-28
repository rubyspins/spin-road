# frozen_string_literal: true

# Password hashing for apps that keep their own accounts, on both runtimes. Opt in:
#
#   require "road/password"
#   stored = Road::Password.digest(password)           # PBKDF2-HMAC-SHA256 by default
#   Road::Password.verify(password, stored)            # => true or false, PBKDF2 or Argon2id
#   Road::Password.needs_rehash?(stored)               # => true: digest it again now
#   Road::Password.refuse(password)                    # => false, for an account that does not exist
#
# PBKDF2-HMAC-SHA256 is the default (600,000 iterations as OWASP recommends, random
# 16-byte salt, 32-byte key):
#
#   $pbkdf2-sha256$i=600000$<salt, base64url>$<key, base64url>
#
# Argon2id is opt-in (requires OpenSSL 3.2+ EVP_KDF ARGON2ID, or gem "argon2" on CRuby).
# Select it at boot so a host without Argon2 fails loudly instead of downgrading:
#
#   Road::Password.use(:argon2id)                      # OWASP: m=19456 (19 MiB), t=2, p=1
#
# Or pass algorithm: :argon2id per call. Argon2id uses the standard PHC string format
# (standard base64 without padding), interoperable with Rust/Axum (argon2 crate), Rails,
# Python and PHP:
#
#   $argon2id$v=19$m=19456,t=2,p=1$<salt, base64>$<hash, base64>
#
# Digests from a Rails app: require "road/bcrypt" too.
#
# verify detects either scheme, validates bounds before allocating memory, re-derives
# and compares in constant time. It answers false, never raises, for malformed, foreign
# or out-of-bounds strings. Argon2id derivations pass through a per-process semaphore
# (default max_concurrent: 2) to bound peak memory under concurrency.
# Passwords are bytes (no Unicode normalization): empty or over 4096 bytes raises
# ArgumentError in digest and returns false in verify. Nothing here logs.
require "openssl"
require "securerandom"
require_relative "secure"
require_relative "argon2"

class Road
  module Password
    class UnsupportedError < StandardError; end

    SCHEME = "pbkdf2-sha256"
    ITERATIONS = 600_000
    MIN_ITERATIONS = 1_000
    MAX_ITERATIONS = 10_000_000

    ARGON2_SCHEME = "argon2id"
    ARGON2_VERSION = 19
    ARGON2_MEMORY = 19_456      # KiB (19 MiB): OWASP default with t=2, p=1
    ARGON2_ITERATIONS = 2
    ARGON2_PARALLELISM = 1
    ARGON2_MIN_MEMORY = 32      # KiB (RFC 9106 also requires m >= 8 * p)
    ARGON2_MAX_MEMORY = 131_072 # KiB (128 MiB): prevents memory-exhaustion DoS
    ARGON2_MIN_ITERATIONS = 1
    ARGON2_MAX_ITERATIONS = 20
    ARGON2_MIN_PARALLELISM = 1
    ARGON2_MAX_PARALLELISM = 8
    ARGON2_MIN_SALT = 8
    ARGON2_MAX_SALT = 64
    ARGON2_MIN_KEY = 16
    ARGON2_MAX_KEY = 64
    ARGON2_MAX_CONCURRENT = 2

    SALT_BYTES = 16
    KEY_BYTES = 32
    MAX_PASSWORD_BYTES = 4096
    MAX_STORED = 256 # bytes: far above any string digest writes

    ARGON2_GATE = Road::Semaphore.new(ARGON2_MAX_CONCURRENT)

    @algorithm = :pbkdf2
    @pbkdf2_iterations = ITERATIONS
    @argon2_memory = ARGON2_MEMORY
    @argon2_iterations = ARGON2_ITERATIONS
    @argon2_parallelism = ARGON2_PARALLELISM

    def self.algorithm = @algorithm
    def self.argon2_available? = Road::Argon2.available?
    def self.argon2_max_concurrent = ARGON2_GATE.limit

    # Configures the active default algorithm at boot. Choosing :argon2id verifies
    # runtime OpenSSL/gem availability immediately and raises UnsupportedError if
    # unavailable rather than downgrading silently.
    def self.use(algorithm, iterations: nil, memory: nil, parallelism: nil, max_concurrent: nil)
      if algorithm == :pbkdf2
        raise ArgumentError, "memory/parallelism/max_concurrent are only for :argon2id" if memory || parallelism || max_concurrent

        iter = iterations.nil? ? ITERATIONS : iterations
        validate_pbkdf2_iterations!(iter)
        @algorithm = :pbkdf2
        @pbkdf2_iterations = iter
      elsif algorithm == :argon2id
        check_argon2_available!
        mem = memory.nil? ? ARGON2_MEMORY : memory
        iter = iterations.nil? ? ARGON2_ITERATIONS : iterations
        par = parallelism.nil? ? ARGON2_PARALLELISM : parallelism
        conc = max_concurrent.nil? ? ARGON2_MAX_CONCURRENT : max_concurrent
        validate_argon2_params!(mem, iter, par)
        raise ArgumentError, "max_concurrent must be a positive Integer" unless conc.is_a?(Integer) && conc >= 1

        @algorithm = :argon2id
        @argon2_memory = mem
        @argon2_iterations = iter
        @argon2_parallelism = par
        ARGON2_GATE.limit = conc
      else
        raise ArgumentError, "unknown password algorithm: #{algorithm.inspect} (expected :pbkdf2 or :argon2id)"
      end
      @algorithm
    end

    def self.check_argon2_available!(available = argon2_available?)
      return true if available

      raise UnsupportedError,
        "Argon2id is unavailable: requires OpenSSL 3.2+ (EVP_KDF ARGON2ID, e.g. Debian 13 or Homebrew openssl@3) " \
        "natively; on CRuby, OpenSSL 3.2+ with gem \"fiddle\" in the Gemfile (Ruby 4.0 no longer ships it by default) " \
        "or gem \"argon2\""
    end

    def self.digest(password, algorithm: nil, iterations: nil, memory: nil, parallelism: nil)
      raise ArgumentError, "password must be a non-empty String of at most #{MAX_PASSWORD_BYTES} bytes" unless usable?(password)

      algo = algorithm.nil? ? @algorithm : algorithm
      if algo == :pbkdf2
        raise ArgumentError, "memory/parallelism are only for :argon2id" if memory || parallelism

        iter = iterations.nil? ? @pbkdf2_iterations : iterations
        validate_pbkdf2_iterations!(iter)
        format_digest(password, SecureRandom.random_bytes(SALT_BYTES), iter)
      elsif algo == :argon2id
        check_argon2_available!
        mem = memory.nil? ? @argon2_memory : memory
        iter = iterations.nil? ? @argon2_iterations : iterations
        par = parallelism.nil? ? @argon2_parallelism : parallelism
        validate_argon2_params!(mem, iter, par)
        format_argon2id(password, SecureRandom.random_bytes(SALT_BYTES), mem, iter, par, KEY_BYTES)
      else
        raise ArgumentError, "unknown password algorithm: #{algo.inspect} (expected :pbkdf2 or :argon2id)"
      end
    end

    def self.verify(password, stored)
      return false unless usable?(password)
      return false unless stored.is_a?(String) && stored.bytesize <= MAX_STORED

      if stored.start_with?("$#{SCHEME}$")
        parsed = parse(stored)
        return false if parsed.nil?

        salt, iterations, = parsed
        Road.secure_compare(format_digest(password, salt, iterations), stored) || wrong(password)
      elsif stored.start_with?("$#{ARGON2_SCHEME}$")
        parsed = parse_argon2id(stored)
        return false if parsed.nil?
        return false unless argon2_available?

        salt, mem, iter, par, expected_key = parsed
        derived = derive_argon2id(password, salt, mem, iter, par, expected_key.bytesize)
        Road.secure_compare(derived, expected_key) || wrong(password)
      else
        verify_imported(password, stored)
      end
    end

    # The answer when no account has the name someone signs in with: false, after the work of a
    # wrong password, so the time does not tell who has an account.
    def self.refuse(password)
      return false unless usable?(password)

      digest(password)
      wrong(password)
    end

    def self.wrong(password)
      imported_work(password)
      false
    end

    # road/bcrypt replaces these two: digests from another app, and the work of checking one.
    def self.verify_imported(_password, _stored) = false
    def self.imported_work(_password) = nil

    # True when stored is invalid, uses a different scheme (e.g. PBKDF2 when Argon2id
    # is selected), or is below the target cost: digest the password again right after
    # a successful verify.
    def self.needs_rehash?(stored, algorithm: nil, iterations: nil, memory: nil, parallelism: nil)
      algo = algorithm.nil? ? @algorithm : algorithm
      if algo == :pbkdf2
        target_iter = iterations.nil? ? @pbkdf2_iterations : iterations
        validate_pbkdf2_iterations!(target_iter)
        parsed = parse(stored)
        parsed.nil? || parsed[1] < target_iter
      elsif algo == :argon2id
        target_mem = memory.nil? ? @argon2_memory : memory
        target_iter = iterations.nil? ? @argon2_iterations : iterations
        target_par = parallelism.nil? ? @argon2_parallelism : parallelism
        validate_argon2_params!(target_mem, target_iter, target_par)
        parsed = parse_argon2id(stored)
        return true if parsed.nil?

        _, mem, iter, par, = parsed
        mem < target_mem || iter < target_iter || par < target_par
      else
        raise ArgumentError, "unknown password algorithm: #{algo.inspect} (expected :pbkdf2 or :argon2id)"
      end
    end

    # [salt bytes, iterations, key bytes], or nil when stored is not a PBKDF2 digest
    # within the allowed bounds.
    def self.parse(stored)
      return nil unless stored.is_a?(String) && stored.bytesize <= MAX_STORED

      stored = stored.b
      parts = stored.split("$", -1)
      return nil unless parts.length == 5 && parts[0].empty? && parts[1] == SCHEME && parts[2].start_with?("i=")

      count = parts[2][2, parts[2].length - 2]
      return nil unless !count.empty? && count.length <= 8 && Road.digits?(count) && !count.start_with?("0")

      iterations = count.to_i
      return nil if iterations < MIN_ITERATIONS || iterations > MAX_ITERATIONS

      salt = Road.unbase64url(parts[3])
      key = Road.unbase64url(parts[4])
      return nil if salt.nil? || key.nil? || salt.bytesize != SALT_BYTES || key.bytesize != KEY_BYTES

      [salt, iterations, key]
    end

    # [salt bytes, memory_kib, iterations, parallelism, key bytes], or nil when stored
    # is not a valid PHC Argon2id v=19 string within the fixed safety limits. Checks
    # every bound before any derivation memory is allocated.
    def self.parse_argon2id(stored)
      return nil unless stored.is_a?(String) && stored.bytesize <= MAX_STORED

      raw = stored.b
      parts = raw.split("$", -1)
      return nil unless parts.length == 6 && parts[0].empty? && parts[1] == ARGON2_SCHEME && parts[2] == "v=#{ARGON2_VERSION}"

      params = parts[3].split(",", -1)
      return nil unless params.length == 3

      mem = parse_uint_param(params[0], "m=", 6)
      iter = parse_uint_param(params[1], "t=", 2)
      par = parse_uint_param(params[2], "p=", 2)
      return nil if mem.nil? || iter.nil? || par.nil?
      return nil if mem < ARGON2_MIN_MEMORY || mem > ARGON2_MAX_MEMORY
      return nil if iter < ARGON2_MIN_ITERATIONS || iter > ARGON2_MAX_ITERATIONS
      return nil if par < ARGON2_MIN_PARALLELISM || par > ARGON2_MAX_PARALLELISM
      return nil if mem < 8 * par

      salt = b64_decode(parts[4])
      key = b64_decode(parts[5])
      return nil if salt.nil? || key.nil?
      return nil if salt.bytesize < ARGON2_MIN_SALT || salt.bytesize > ARGON2_MAX_SALT
      return nil if key.bytesize < ARGON2_MIN_KEY || key.bytesize > ARGON2_MAX_KEY

      [salt, mem, iter, par, key]
    end

    def self.usable?(password) = password.is_a?(String) && !password.empty? && password.bytesize <= MAX_PASSWORD_BYTES

    def self.format_digest(password, salt, iterations)
      key = OpenSSL::KDF.pbkdf2_hmac(password, salt:, iterations:, length: KEY_BYTES, hash: "SHA256")
      "$#{SCHEME}$i=#{iterations}$#{Road.base64url(salt)}$#{Road.base64url(key)}"
    end

    def self.format_argon2id(password, salt, memory, iterations, parallelism, key_length = KEY_BYTES)
      key = derive_argon2id(password, salt, memory, iterations, parallelism, key_length)
      "$#{ARGON2_SCHEME}$v=#{ARGON2_VERSION}$m=#{memory},t=#{iterations},p=#{parallelism}$#{b64_encode(salt)}$#{b64_encode(key)}"
    end

    def self.derive_argon2id(password, salt, memory, iterations, parallelism, key_length)
      ARGON2_GATE.acquire do
        Road::Argon2.derive(password, salt, memory, iterations, parallelism, key_length)
      end
    end

    # Standard RFC 4648 base64 without '=' padding (PHC string format).
    def self.b64_encode(bytes) = [bytes].pack("m0").delete("=")

    def self.b64_decode(str)
      return nil if str.empty? || (str.length % 4) == 1
      return nil unless str.match?(%r{\A[A-Za-z0-9+/]+\z})

      padded = str + ("=" * ((4 - (str.length % 4)) % 4))
      decoded = padded.unpack1("m0")
      return nil unless b64_encode(decoded) == str

      decoded
    rescue ArgumentError
      nil
    end

    def self.parse_uint_param(part, prefix, max_digits)
      return nil unless part.start_with?(prefix)

      digits = part[prefix.length, part.length - prefix.length]
      return nil if digits.empty? || digits.length > max_digits || digits.start_with?("0") || !Road.digits?(digits)

      digits.to_i
    end

    def self.validate_pbkdf2_iterations!(iterations)
      return if iterations.is_a?(Integer) && iterations >= MIN_ITERATIONS && iterations <= MAX_ITERATIONS

      raise ArgumentError, "iterations must be an Integer from #{MIN_ITERATIONS} to #{MAX_ITERATIONS}"
    end

    def self.validate_argon2_params!(memory, iterations, parallelism)
      unless memory.is_a?(Integer) && memory >= ARGON2_MIN_MEMORY && memory <= ARGON2_MAX_MEMORY
        raise ArgumentError, "memory must be an Integer from #{ARGON2_MIN_MEMORY} to #{ARGON2_MAX_MEMORY} KiB"
      end
      unless iterations.is_a?(Integer) && iterations >= ARGON2_MIN_ITERATIONS && iterations <= ARGON2_MAX_ITERATIONS
        raise ArgumentError, "iterations must be an Integer from #{ARGON2_MIN_ITERATIONS} to #{ARGON2_MAX_ITERATIONS}"
      end
      unless parallelism.is_a?(Integer) && parallelism >= ARGON2_MIN_PARALLELISM && parallelism <= ARGON2_MAX_PARALLELISM
        raise ArgumentError, "parallelism must be an Integer from #{ARGON2_MIN_PARALLELISM} to #{ARGON2_MAX_PARALLELISM}"
      end
      return unless memory < 8 * parallelism

      raise ArgumentError, "memory (#{memory} KiB) must be at least 8 * parallelism (#{8 * parallelism} KiB)"
    end
  end
end
