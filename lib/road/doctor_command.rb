# `road doctor [--json]`: what is missing on this machine for the app in the current
# directory. Reads only; it never runs the app and never prints environment values.
#
# Every check has an ID that stays the same, for the JSON and for the optional spin-doctor
# gem: when that is in the app's bundle, its checks are added, except those made here.
#
# CRuby only, never required by an app.
require "json"
require "rbconfig"
require_relative "version"
require_relative "agents_command"
require_relative "argon2"
require_relative "frontend"
require_relative "rack_middleware"
require_relative "toolchain"

class Road
  class DoctorCommand
    SCHEMA = 1
    PROVIDER = "spin-doctor"
    BROKEN = "doctor.provider"
    # What the text says for each status.
    WORDS = { pass: "ok", failure: "missing", warning: "warning", skipped: "optional" }.freeze
    GEMS = { "spin-off" => "Road::SQLite, Spinoff and migrations", "rack" => "serving on CRuby", "puma" => "serving on CRuby" }.freeze
    SQLITE = %w[/opt/homebrew/opt/sqlite/lib/libsqlite3.dylib /usr/local/opt/sqlite/lib/libsqlite3.dylib
                /usr/lib/x86_64-linux-gnu/libsqlite3.so.0 /usr/lib/aarch64-linux-gnu/libsqlite3.so.0
                /usr/lib64/libsqlite3.so.0 /usr/lib/libsqlite3.so.0].freeze

    # The members of a SpinDoctor::Result, so that both print alike.
    Check = Struct.new(:id, :status, :title, :evidence, :remedy)

    def self.help(program = "road doctor")
      <<~TEXT
        #{program} [--json]
          Checks Ruby, the road, spin-off, rack and puma gems, a Spinel checkout at
          Road::SPINEL, a C compiler, git, SQLite, and Argon2id availability. Prints ok or
          what is missing, and never the values of environment variables. With the spin-doctor
          gem in the bundle it checks the project too. --json prints one JSON document.
          Exits 1 when a required check is missing, 2 when a check itself broke.
      TEXT
    end

    def self.run(argv, program = "road doctor", out: $stdout, err: $stderr, env: ENV)
      if (argv - ["--json"]).any? || argv.size > 1
        err.puts "road: usage: #{program} [--json]"
        return 2
      end
      doctor = new(Dir.pwd, env)
      out.puts(argv.empty? ? doctor.text : doctor.json)
      doctor.status
    end

    # The checks of spin-doctor that found something, except the IDs in skip. None without the gem.
    # The bundle has activated every gem in it by now. One that is only installed is left alone.
    def self.provided(dir, env, skip:, runtime: :native)
      return [] unless Gem.loaded_specs.key?(PROVIDER)

      require "spin_doctor"
      SpinDoctor.check(dir, runtime:, env:, skip:).results.reject { |result| result.status == :skipped }
    rescue StandardError, ScriptError => e
      # The class alone: a message may hold a path.
      [Check.new(BROKEN, :failure, PROVIDER, "is in the bundle and broke (#{e.class})", "Update it, or take it out of the Gemfile")]
    end

    def initialize(dir, env)
      @dir = dir
      @env = env
      made = [ruby, road, *gems, spinel, openssl, c_compiler, git, sqlite, argon2id, middleware, frontend, agents].compact
      @checks = made + self.class.provided(dir, env, skip: made.map(&:id))
      @failed = @checks.count { |check| check.status == :failure }
    end

    def status
      return 2 if @checks.any? { |check| check.id == BROKEN }

      @failed.zero? ? 0 : 1
    end

    def json = JSON.pretty_generate(schema: SCHEMA, ok: @failed.zero?, results: @checks.map(&:to_h))

    def text = [*@checks.map { |check| line(check) }, @failed.zero? ? "doctor: all checks pass" : "doctor: #{@failed} missing"]

    private

    def line(check) = format("%-8s %-15s %s", WORDS.fetch(check.status), check.title, [check.evidence, check.remedy].compact.join(". "))

    def check(id, title, good, detail) = Check.new(id, good ? :pass : :failure, title, detail, nil)

    def ruby
      good = Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.4")
      check("ruby.version", "Ruby", good, good ? RUBY_VERSION : "#{RUBY_VERSION}, Road needs 3.4 or later")
    end

    def road = check("gem.spin-road", "road", true, Road::VERSION)

    def gems
      GEMS.map do |name, use|
        version = gem_version(name)
        check("gem.#{name}", name, version, version || "not in this bundle (needed for #{use})")
      end
    end

    def gem_version(name)
      Gem::Specification.find_by_name(name).version.to_s
    rescue Gem::MissingSpecError
      nil
    end

    def spinel
      toolchain = Toolchain.resolve(env: @env)
      check("spinel.compiler", "Spinel", toolchain.ok?, toolchain.detail)
    end

    # Only a warning: apps without accounts don't need it.
    def openssl
      root = Toolchain.resolve(env: @env).root
      return if root.nil? || Toolchain.openssl?(root)

      Check.new("spinel.openssl", :warning, "OpenSSL", Toolchain::NO_OPENSSL, Toolchain::OPENSSL_REMEDY)
    end

    def c_compiler
      found = %w[cc clang gcc].find { |tool| on_path(tool) }
      check("tools.cc", "C compiler", found, found ? "#{found} on PATH" : "none of cc, clang, gcc on PATH (Spinel needs one)")
    end

    def git
      found = on_path("git")
      check("tools.git", "git", found, found ? "on PATH" : "not on PATH (road-build reads the Spinel revision with it)")
    end

    def on_path(tool) = Toolchain.on_path(tool, env: @env)

    def sqlite
      found = SQLITE.find { |path| File.exist?(path) }
      # macOS keeps it in the dyld cache.
      found ||= "the system libsqlite3" if RbConfig::CONFIG["host_os"].include?("darwin")
      check("lib.sqlite", "SQLite", found, found || "libsqlite3 not found (native apps with Road::SQLite link it)")
    end

    def argon2id
      if Argon2.available?
        backend = Argon2.backend == :argon2_gem ? "argon2 gem" : "OpenSSL EVP_KDF"
        return Check.new("lib.argon2", :pass, "Argon2id", "available (#{backend})")
      end
      Check.new("lib.argon2", :skipped, "Argon2id",
        "unavailable (optional; needs OpenSSL 3.2+ natively, or on CRuby OpenSSL 3.2+ with gem \"fiddle\" in the Gemfile, " \
        "or gem \"argon2\"; PBKDF2 works)")
    end

    def middleware
      found = RackMiddleware.warning(@dir)
      Check.new("app.middleware", found ? :warning : :pass, "config.ru", found || "no Rack middleware detected")
    end

    # nil for an app without a frontend.
    def frontend
      return unless Frontend.present?(@dir)

      spec, problem = Frontend.load(@dir)
      problem ||= Frontend.check_prerequisites(spec, env: @env, require_installed: false).join("; ")
      return check("app.frontend", "frontend", false, problem) unless problem.empty?

      state = spec.installed? ? "dependencies installed" : "dependencies not installed (run road spin-up)"
      check("app.frontend", "frontend", true, "#{spec.dir}/ (#{spec.package_manager}, #{state})")
    end

    # nil unless an older Road wrote what the file says about Road.
    def agents
      return unless AgentsCommand.old?(@dir)

      Check.new("app.agents", :warning, AgentsCommand::FILE, "Road's part is not the one of this version", "Run road agents")
    end
  end
end
