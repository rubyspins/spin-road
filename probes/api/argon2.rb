# Road::Password Argon2id opt-in parity probe (CRuby and Spinel native).
#
# Verifies PBKDF2 default, strict PHC parsing and cost limits before allocating memory,
# boot-time failure without silent downgrade when unavailable, needs_rehash? migration
# from PBKDF2, and (where OpenSSL 3.2+ or the argon2 gem provides ARGON2ID) real
# cross-verification against Rust/Axum (argon2 0.5), CRuby, and native Spinel vectors.
require_relative "../../lib/road/password"

SECRET = "correct horse 馬"
PBKDF2_FAST = "$pbkdf2-sha256$i=1000$MPU38FOsbmeaVDnMJ_8pJg$h0Tr7p_nqqX9M9WmZrS3duPxSbl_1V_mqnFJ8xXOQCI"
PBKDF2_DEFAULT = "$pbkdf2-sha256$i=600000$S6lmHEySsvrbz_2jijmFLA$I-bOuqLaYCzzP4NK5W0HzRfiZ99aVJkGUl7PtdFlXmw"

# Verified PHC vectors produced by Rust argon2 0.5 (Axum), CRuby, and Spinel native:
AXUM_OWASP = "$argon2id$v=19$m=19456,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o"
AXUM_P4 = "$argon2id$v=19$m=64,t=3,p=4$c2hvcnQxMmJ5dGVz$YJUGfmU4mq0tDQAMLzr4xxuZY1Xb1mDRs5f8F4DKrik"
CRUBY_OWASP = "$argon2id$v=19$m=19456,t=2,p=1$N8kWGb7K5qgNh0RpueHRJQ$K+LOxkxg+KgEKoUVcNotbouOiqapK4FOQOW+bwb7P5c"
NATIVE_OWASP = "$argon2id$v=19$m=19456,t=2,p=1$oTOxYZWmdg2GmFzfqOeyNw$UCnDdk+VIXimcL3iWTliDWXqMAvpKMeGUIrzwHU9dbs"

def expect(label, actual, expected)
  raise "#{label}: expected #{expected.inspect}, got #{actual.inspect}" unless actual == expected
end

# 1. PBKDF2 remains the default algorithm.
expect("default algorithm", Road::Password.algorithm, :pbkdf2)
pbkdf2_fresh = Road::Password.digest(SECRET, iterations: 1000)
expect("default digest is pbkdf2", pbkdf2_fresh.start_with?("$pbkdf2-sha256$i=1000$"), true)
expect("pbkdf2 verifies", Road::Password.verify(SECRET, pbkdf2_fresh), true)
puts "default pbkdf2 preserved: ok"

# 2. Strict PHC parsing and bounds enforcement BEFORE any derivation memory is allocated.
# A tampered hash asking for 4 GiB (m=4194304) must be rejected immediately with zero allocation.
t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
malformed = {
  "4 GiB memory DoS" => "$argon2id$v=19$m=4194304,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "memory over max" => "$argon2id$v=19$m=131073,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "memory under min" => "$argon2id$v=19$m=16,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "memory < 8*p" => "$argon2id$v=19$m=32,t=2,p=5$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "huge memory digits" => "$argon2id$v=19$m=999999999999,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "leading zero memory" => "$argon2id$v=19$m=064,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "t=0" => "$argon2id$v=19$m=64,t=0,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "t over max" => "$argon2id$v=19$m=64,t=21,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "p=0" => "$argon2id$v=19$m=64,t=2,p=0$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "p over max" => "$argon2id$v=19$m=64,t=2,p=9$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "wrong version" => "$argon2id$v=18$m=64,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "missing version" => "$argon2id$m=64,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "argon2i variant" => "$argon2i$v=19$m=64,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "argon2d variant" => "$argon2d$v=19$m=64,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "bcrypt foreign" => "$2b$12$R9h/cIPz0gi.URNNX3kh2OPST9/PgBkqquzi.Ss7KIUgO2t0jWMUW",
  "padded base64" => "$argon2id$v=19$m=64,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ==$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o=",
  "base64url chars" => "$argon2id$v=19$m=64,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$K-LOxkxg_KgEKoUVcNotbouOiqapK4FOQOW-bwb7P5c",
  "non-canonical b64" => "$argon2id$v=19$m=64,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZR$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "short salt" => "$argon2id$v=19$m=64,t=2,p=1$c2hvcnQ$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "short key" => "$argon2id$v=19$m=64,t=2,p=1$YXh1bV9zYWx0XzE2Ynl0ZQ$c2hvcnRrZXk",
  "extra field" => "#{AXUM_OWASP}$extra",
  "over MAX_STORED" => "$argon2id$v=19$m=64,t=2,p=1$#{"A" * 240}$nWUnH5GUrJbvUgaL5NuRUYDs4oJHvfsn2MfZphg5J8o",
  "empty" => "",
  "nil" => nil
}
malformed.each do |label, stored|
  expect("parse_argon2id #{label}", Road::Password.parse_argon2id(stored), nil)
  expect("verify #{label}", Road::Password.verify(SECRET, stored), false)
  expect("needs_rehash #{label}", Road::Password.needs_rehash?(stored, algorithm: :argon2id), true)
end
reject_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0
raise "malformed rejection took too long: #{reject_ms} ms" if reject_ms > 500.0

puts "malformed and out-of-bounds rejected without allocating: #{malformed.size} cases ok"

# 3. needs_rehash? migration from PBKDF2 to Argon2id and never downgrading stronger costs.
expect("pbkdf2 needs rehash to argon2id", Road::Password.needs_rehash?(PBKDF2_DEFAULT, algorithm: :argon2id), true)
expect("axum owasp current cost", Road::Password.needs_rehash?(AXUM_OWASP, algorithm: :argon2id), false)
expect("axum p4 lower memory", Road::Password.needs_rehash?(AXUM_P4, algorithm: :argon2id), true)
expect("stronger memory not downgraded", Road::Password.needs_rehash?(AXUM_OWASP.sub("m=19456", "m=65536"), algorithm: :argon2id), false)
expect("stronger iter not downgraded", Road::Password.needs_rehash?(AXUM_OWASP.sub("t=2", "t=4"), algorithm: :argon2id), false)
expect("argon2id needs rehash if target pbkdf2", Road::Password.needs_rehash?(AXUM_OWASP, algorithm: :pbkdf2), true)
puts "needs_rehash migration and cost rules: ok"

# 4. Boot-time unavailable error (clear diagnostic, never silently downgrades).
begin
  Road::Password.check_argon2_available!(false)
  raise "expected UnsupportedError"
rescue Road::Password::UnsupportedError => e
  raise "unclear error: #{e.message}" unless e.message.include?("OpenSSL 3.2+")
end
expect("algorithm unchanged after failed check", Road::Password.algorithm, :pbkdf2)
puts "unavailable check raises UnsupportedError without downgrade: ok"

# 5. Argument validation on use and digest.
begin
  Road::Password.use(:unknown)
  raise "expected ArgumentError"
rescue ArgumentError
  nil
end
begin
  Road::Password.digest(SECRET, algorithm: :pbkdf2, memory: 64)
  raise "expected ArgumentError"
rescue ArgumentError
  nil
end
begin
  Road::Password.validate_argon2_params!(131_073, 2, 1)
  raise "expected ArgumentError"
rescue ArgumentError
  nil
end
begin
  Road::Password.validate_argon2_params!(32, 2, 5)
  raise "expected ArgumentError"
rescue ArgumentError
  nil
end
puts "parameter validation: ok"

# 6. Runtime derivation & cross-verification (executes full Argon2id on OpenSSL 3.2+ / gem,
#    and verifies clean UnsupportedError failure without downgrade on OpenSSL 3.0).
if Road::Password.argon2_available?
  expect("verify Axum OWASP", Road::Password.verify(SECRET, AXUM_OWASP), true)
  expect("verify Axum p=4 12-byte salt", Road::Password.verify(SECRET, AXUM_P4), true)
  expect("verify CRuby OWASP", Road::Password.verify(SECRET, CRUBY_OWASP), true)
  expect("verify native OWASP", Road::Password.verify(SECRET, NATIVE_OWASP), true)
  expect("wrong password fails", Road::Password.verify("wrong password", AXUM_OWASP), false)
  expect("empty password fails", Road::Password.verify("", AXUM_OWASP), false)

  # Fixed-salt determinism matches Axum vectors byte for byte
  expect("format matches Axum OWASP",
    Road::Password.format_argon2id(SECRET, "axum_salt_16byte", 19_456, 2, 1, 32),
    AXUM_OWASP)
  expect("format matches Axum p=4",
    Road::Password.format_argon2id(SECRET, "short12bytes", 64, 3, 4, 32),
    AXUM_P4)

  # Raw bytes only: decomposed vs composed UTF-8 do not match
  composed = Road::Password.digest("é", algorithm: :argon2id, memory: 64, iterations: 1, parallelism: 1)
  expect("decomposed vs composed", Road::Password.verify("e\u0301", composed), false)

  # Boot-time opt-in Road::Password.use(:argon2id, ...)
  Road::Password.use(:argon2id, memory: 64, iterations: 2, parallelism: 1, max_concurrent: 3)
  expect("active algorithm is argon2id", Road::Password.algorithm, :argon2id)
  expect("max_concurrent updated", Road::Password.argon2_max_concurrent, 3)

  h1 = Road::Password.digest(SECRET)
  h2 = Road::Password.digest(SECRET)
  expect("fresh phc prefix", h1.start_with?("$argon2id$v=19$m=64,t=2,p=1$"), true)
  expect("random salts differ", h1 != h2, true)
  expect("fresh verifies", Road::Password.verify(SECRET, h1), true)
  expect("fresh needs_rehash false", Road::Password.needs_rehash?(h1), false)
  expect("pbkdf2 still verifies under argon2id mode", Road::Password.verify(SECRET, PBKDF2_FAST), true)
  expect("pbkdf2 needs_rehash true under argon2id mode", Road::Password.needs_rehash?(PBKDF2_FAST), true)

  # Restore default
  Road::Password.use(:pbkdf2)
  expect("restored pbkdf2", Road::Password.algorithm, :pbkdf2)
else
  begin
    Road::Password.use(:argon2id)
    raise "expected UnsupportedError on system without Argon2"
  rescue Road::Password::UnsupportedError
    nil
  end
  expect("algorithm stayed pbkdf2", Road::Password.algorithm, :pbkdf2)
  begin
    Road::Password.digest(SECRET, algorithm: :argon2id)
    raise "expected UnsupportedError on digest"
  rescue Road::Password::UnsupportedError
    nil
  end
  expect("verify argon2 returns false without raising", Road::Password.verify(SECRET, AXUM_OWASP), false)
  expect("pbkdf2 unaffected", Road::Password.verify(SECRET, PBKDF2_FAST), true)
end
puts "runtime argon2 behavior: ok"
