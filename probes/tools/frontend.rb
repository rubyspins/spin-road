# frozen_string_literal: true

# CRuby-only probe for Road::Frontend: opt-in manifest discovery, trust/path confinement
# checks, adapter hook delegation, lockfile-aware warm install detection, prerequisite
# errors for missing tools, and asset sanitization (stripping dotfiles, sourcemaps, symlinks).
require "fileutils"
require "json"
require "stringio"
require "tmpdir"
require_relative "../../lib/road/frontend"

Dir.mktmpdir("road-frontend-unit") do |base|
  tmp = File.realpath(base)

  # 1. Backend-only project (no manifest)
  plain = File.join(tmp, "plain")
  FileUtils.mkdir_p(plain)
  spec, err = Road::Frontend.load(plain)
  puts "plain: present=#{Road::Frontend.present?(plain)} spec=#{spec.nil?} err=#{err.nil?}"

  # 2. Trust & validation rejections
  bad_json = File.join(tmp, "bad_json")
  FileUtils.mkdir_p(bad_json)
  File.write(File.join(bad_json, "road.frontend.json"), "{bad")
  _, err = Road::Frontend.load(bad_json)
  puts "bad_json: #{err.start_with?("invalid road.frontend.json:")}"

  bad_ver = File.join(tmp, "bad_ver")
  FileUtils.mkdir_p(bad_ver)
  File.write(File.join(bad_ver, "road.frontend.json"), '{"version":2}')
  _, err = Road::Frontend.load(bad_ver)
  puts "bad_ver: #{err.include?("unsupported road.frontend.json version 2")}"

  escape_dir = File.join(tmp, "escape_dir")
  FileUtils.mkdir_p(escape_dir)
  File.write(File.join(escape_dir, "road.frontend.json"), '{"version":1,"dir":"../outside"}')
  _, err = Road::Frontend.load(escape_dir)
  puts "escape_dir: #{err.include?("untrusted")}"

  outside = File.join(tmp, "outside_fe")
  FileUtils.mkdir_p(outside)
  File.write(File.join(outside, "package.json"), "{}")
  sym_app = File.join(tmp, "sym_app")
  FileUtils.mkdir_p(sym_app)
  File.symlink(outside, File.join(sym_app, "frontend"))
  File.write(File.join(sym_app, "road.frontend.json"), '{"version":1,"dir":"frontend"}')
  _, err = Road::Frontend.load(sym_app)
  puts "symlink_dir: #{err.include?("escapes project directory")}"

  bad_pm = File.join(tmp, "bad_pm")
  FileUtils.mkdir_p(File.join(bad_pm, "frontend"))
  File.write(File.join(bad_pm, "frontend", "package.json"), "{}")
  File.write(File.join(bad_pm, "road.frontend.json"), '{"version":1,"dir":"frontend","package_manager":"sh"}')
  _, err = Road::Frontend.load(bad_pm)
  puts "bad_pm: #{err.include?("unsupported")}"

  # 3. Valid opted-in project + missing tools + lockfile check + warm install check
  app = File.join(tmp, "bookstore")
  fe = File.join(app, "frontend")
  FileUtils.mkdir_p(fe)
  File.write(File.join(app, "road.frontend.json"), Road::Frontend.default_manifest(adapter: "demo"))
  File.write(File.join(fe, "package.json"), JSON.generate({
    "name" => "bookstore-frontend",
    "engines" => { "node" => ">=22.12.0", "pnpm" => ">=10.0.0" },
    "scripts" => { "dev" => "vite", "typecheck" => "tsc", "test" => "vitest run", "build" => "vite build" }
  }))

  spec, err = Road::Frontend.load(app)
  puts "valid: err=#{err.nil?} dir=#{spec.dir} pm=#{spec.package_manager} lock=#{spec.lockfile_present?} installed=#{spec.installed?}"

  empty_env = { "PATH" => "" }
  missing = Road::Frontend.check_prerequisites(spec, env: empty_env, require_installed: true)
  puts "missing_all: count=#{missing.length} node=#{missing.any? { |m| m.include?("Node.js") }} pm=#{missing.any? do |m|
    m.include?("pnpm")
  end} lock=#{missing.any? do |m|
              m.include?("lockfile")
            end} deps=#{missing.any? do |m|
                        m.include?("not installed")
                      end}"

  # Create fake node + pnpm tools on PATH and a lockfile
  fake_bin = File.join(tmp, "fake_bin")
  FileUtils.mkdir_p(fake_bin)
  File.write(File.join(fake_bin, "node"), "#!/bin/sh\necho v22.15.0\n")
  File.write(File.join(fake_bin, "pnpm"), <<~SH)
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo 12.18.0; exit 0; fi
    if [ "$1" = "install" ]; then
      mkdir -p node_modules/.bin
      echo "layoutVersion: 5" > node_modules/.modules.yaml
      echo "installed $*"
      exit 0
    fi
    if [ "$1" = "run" ] && [ "$2" = "typecheck" ]; then echo "tc ok"; exit 0; fi
    if [ "$1" = "run" ] && [ "$2" = "test" ]; then echo "test ok"; exit 0; fi
    if [ "$1" = "run" ] && [ "$2" = "build" ]; then
      out="$4"
      mkdir -p "$out/assets" "$out/.hidden"
      echo "<html>ok</html>" > "$out/index.html"
      echo "console.log(1)" > "$out/assets/index-Ab12Cd34.js"
      echo "{}" > "$out/assets/index-Ab12Cd34.js.map"
      echo "SECRET=1" > "$out/.env"
      echo "x" > "$out/.hidden/secret.txt"
      ln -s /etc/passwd "$out/bad_link"
      exit 0
    fi
    exit 1
  SH
  File.chmod(0o755, File.join(fake_bin, "node"))
  File.chmod(0o755, File.join(fake_bin, "pnpm"))
  File.write(File.join(fe, "pnpm-lock.yaml"), "lockfileVersion: '9.0'\n")
  fake_env = { "PATH" => "#{fake_bin}:/bin:/usr/bin" }

  out = StringIO.new
  err_io = StringIO.new
  code1 = Road::Frontend.prepare(spec, out:, err: err_io, env: fake_env)
  puts "prepare_cold: code=#{code1} installed=#{spec.installed?} msg=#{out.string.strip}"

  out2 = StringIO.new
  code2 = Road::Frontend.prepare(spec, out: out2, err: err_io, env: fake_env)
  puts "prepare_warm: code=#{code2} msg=#{out2.string.strip}"

  # Changing lockfile invalidates warm stamp
  File.write(File.join(fe, "pnpm-lock.yaml"), "lockfileVersion: '9.0'\n# updated\n")
  puts "lock_changed: installed=#{spec.installed?}"
  Road::Frontend.prepare(spec, out: StringIO.new, err: StringIO.new, env: fake_env)
  puts "reprepared: installed=#{spec.installed?}"

  # Tests + build + sanitization
  tout = StringIO.new
  terr = StringIO.new
  tcode = Road::Frontend.run_tests(spec, out: tout, err: terr, env: fake_env)
  puts "tests: code=#{tcode} lines=#{tout.string.lines.map(&:strip).join(" | ")}"

  staged = File.join(tmp, "staged_assets")
  bres = Road::Frontend.build_assets(spec, staged, env: fake_env)
  kept = Dir.glob("**/*", File::FNM_DOTMATCH, base: staged)
    .reject { |p| p == "." || p == ".." || p.end_with?("/.", "/..") }
    .sort
  puts "build: ok=#{bres.ok?} files=#{bres.files} kept=#{kept.join(",")}"

  # 4. Adapter hook delegation
  plugin_lib = File.join(tmp, "plugin_lib")
  FileUtils.mkdir_p(File.join(plugin_lib, "spin_custom"))
  File.write(File.join(plugin_lib, "spin_custom", "road_frontend.rb"), <<~RUBY)
    module SpinCustom
      module RoadFrontend
        def self.prepare_command(_spec, offline: false)
          offline ? ["pnpm", "install", "--frozen-lockfile", "--offline", "--custom"] : ["pnpm", "install", "--frozen-lockfile", "--custom"]
        end
        def self.dev_command(_spec, host:, port:, backend_url:)
          [["pnpm", "exec", "custom-dev", host, port.to_s], {"BACKEND_URL" => backend_url, "CUSTOM" => "1"}]
        end
        def self.test_commands(_spec)
          [["lint", ["pnpm", "run", "lint"]]]
        end
      end
    end
  RUBY
  $LOAD_PATH.unshift(plugin_lib)
  File.write(File.join(app, "road.frontend.json"), Road::Frontend.default_manifest(adapter: "custom"))
  cspec, cerr = Road::Frontend.load(app)
  dcmd, denv = cspec.dev_command(host: "127.0.0.1", port: 5173, backend_url: "http://127.0.0.1:4599")
  puts "adapter: err=#{cerr.nil?} prep=#{cspec.prepare_command(offline: true).last} dev=#{dcmd.join(" ")} env=#{denv["CUSTOM"]} tests=#{cspec.test_commands.map(&:first).join(",")}"

  puts "loopback: #{Road::Frontend.loopback_host?("127.0.0.1")} #{Road::Frontend.loopback_host?("localhost")} #{Road::Frontend.loopback_host?("::1")} #{Road::Frontend.loopback_host?("0.0.0.0")}"
end
