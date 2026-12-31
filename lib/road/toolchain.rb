# Resolves the pinned Spinel compiler for road setup, doctor, build, test, spin-up and
# optional SpinDoctor. CRuby only, never required by an app.
#
# Precedence:
#   1. Explicit SPINEL_ROOT (when set and non-empty). Must match Road::SPINEL and have a
#      built bin/spinel; never falls back to the cache and never modifies that checkout.
#   2. Road's user cache, keyed by platform, architecture and full Road::SPINEL revision:
#      ${XDG_CACHE_HOME:-~/.cache}/spin-road/spinel/<platform>-<arch>-<revision>
#   3. Missing (offline; CRuby-only development still works).
#
# PATH and shell profiles are never read for compiler discovery or modified.
require "rbconfig"
require_relative "version"

class Road
  module Toolchain
    Resolution = Struct.new(:status, :source, :root, :binary, :revision, :actual_revision, :detail, keyword_init: true) do
      def ok? = status == :ok
    end

    # Spinel leaves its openssl package out, without a word, on a machine that has no OpenSSL headers.
    NO_OPENSSL = "Spinel was built without OpenSSL, which apps with accounts need"
    OPENSSL_REMEDY = "Install its headers (libssl-dev on Debian and Ubuntu, openssl-devel on Fedora, openssl@3 from Homebrew), " \
                     "then run road setup, or rebuild your own SPINEL_ROOT"

    module_function

    def openssl?(root)
      package = File.join(root, "packages", "openssl")
      !File.directory?(package) || File.file?(File.join(package, "sp_openssl.o"))
    end

    def platform(host_os = RbConfig::CONFIG["host_os"].to_s)
      case host_os.downcase
      when /darwin/ then "darwin"
      when /linux/ then "linux"
      when /freebsd/ then "freebsd"
      when /openbsd/ then "openbsd"
      when /netbsd/ then "netbsd"
      else host_os.downcase.gsub(/[^a-z0-9_]+/, "-")
      end
    end

    def arch(host_cpu = RbConfig::CONFIG["host_cpu"].to_s)
      case host_cpu.downcase
      when "arm64", "aarch64" then "arm64"
      when "x86_64", "amd64" then "x86_64"
      else host_cpu.downcase.gsub(/[^a-z0-9_]+/, "-")
      end
    end

    def cache_key(revision = Road::SPINEL) = "#{platform}-#{arch}-#{revision}"

    def cache_root(env: ENV)
      xdg = env["XDG_CACHE_HOME"]
      if xdg && !xdg.empty?
        File.expand_path(File.join(xdg, "spin-road", "spinel"))
      else
        home = env["HOME"]
        base = home && !home.empty? ? home : Dir.home
        File.expand_path(File.join(base, ".cache", "spin-road", "spinel"))
      end
    end

    def cache_dir(revision = Road::SPINEL, env: ENV) = File.join(cache_root(env:), cache_key(revision))

    # Checks dir as a Spinel checkout at revision with a built bin/spinel.
    # Returns [status, actual_revision, binary_path].
    def inspect_checkout(dir, revision = Road::SPINEL)
      return [:missing, nil, nil] unless File.directory?(dir)

      head = read_command(["git", "-C", dir, "rev-parse", "HEAD"])
      return [:not_git, nil, nil] if head.nil? || head.empty?
      return [:wrong_revision, head, nil] if head != revision

      binary = File.join(dir, "bin", "spinel")
      return [:not_built, head, nil] unless File.file?(binary) && File.executable?(binary)

      version = read_command([binary, "--version"])
      return [:not_built, head, nil] unless version && version.include?(revision[0, 8])

      [:ok, head, binary]
    end

    # Resolves the pinned compiler. Detail messages omit raw environment values so doctor
    # and diagnostic reports never leak SPINEL_ROOT or HOME paths.
    def resolve(env: ENV, revision: Road::SPINEL)
      pin = revision[0, 12]
      explicit = env["SPINEL_ROOT"]
      if explicit && !explicit.empty?
        root = File.expand_path(explicit)
        status, actual, binary = inspect_checkout(root, revision)
        detail = case status
                 when :ok
                   "SPINEL_ROOT at #{pin}, bin/spinel built"
                 when :wrong_revision
                   "SPINEL_ROOT is at #{actual[0, 12]}, not the pinned #{pin} (Road #{Road::VERSION} needs #{pin})"
                 when :not_built
                   "SPINEL_ROOT is at #{pin} but bin/spinel is not built from it"
                 else
                   "SPINEL_ROOT is set but is not a git checkout (not the pinned #{pin})"
                 end
        return Resolution.new(status:, source: :env, root:, binary:,
          revision:, actual_revision: actual, detail:)
      end

      cached = cache_dir(revision, env:)
      status, actual, binary = inspect_checkout(cached, revision)
      if status == :ok
        return Resolution.new(status: :ok, source: :cache, root: cached, binary:,
          revision:, actual_revision: actual,
          detail: "cached at #{pin}, bin/spinel built")
      end

      Resolution.new(status: :missing, source: :none, root: nil, binary: nil,
        revision:, actual_revision: nil,
        detail: "not installed (run road setup, or set SPINEL_ROOT to a checkout at #{pin})")
    end

    def on_path(tool, env: ENV)
      env.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
        next if dir.empty?

        path = File.join(dir, tool)
        return path if File.file?(path) && File.executable?(path)
      end
      nil
    end

    # Checks the build prerequisites needed by `road setup` before fetching or compiling.
    def check_build_tools(env: ENV)
      missing = []
      found = {}
      cc = %w[cc clang gcc].find { |tool| on_path(tool, env:) }
      if cc
        found["C compiler"] = cc
      else
        missing << "C compiler (none of cc, clang, gcc on PATH)"
      end
      {
        "git" => "needed to fetch and verify Spinel",
        "make" => "needed to build Spinel",
        "curl" => "needed by Spinel's `make deps`",
        "tar" => "needed by Spinel's `make deps`"
      }.each do |tool, reason|
        if on_path(tool, env:)
          found[tool] = tool
        else
          missing << "#{tool} (#{reason})"
        end
      end
      { found:, missing: }
    end

    def read_command(cmd)
      out = IO.popen(cmd, err: File::NULL, &:read)
      $?.success? ? out.to_s.strip : nil
    rescue SystemCallError
      nil
    end
  end
end
