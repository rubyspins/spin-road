# road build with a spin.toml that names gems with C code (lib/road/spin_manifest.rb): which
# manifest counts, what the compiler is given and in which order, the shared time budget,
# offline, consent for a gem's own build step, and that a failure keeps the last program.
# Fake spin and spinel (CRuby only, no network); bin/probe builds a real C package.
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/road/version"
require_relative "../../lib/road/spin_manifest"

ROOT = File.expand_path("../..", __dir__)
ROAD_BUILD = File.join(ROOT, "bin/road-build")

def script(path, text)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, "#!/bin/sh\n#{text}")
  File.chmod(0o755, path)
end

Dir.mktmpdir("road-build-spin") do |base|
  tmp = File.realpath(base)
  spinel = File.join(tmp, "spinel")
  bin = File.join(tmp, "bin")
  script(File.join(bin, "git"), "echo #{Road::SPINEL}\n")
  # A spin on PATH must never be used.
  script(File.join(bin, "spin"), "echo 'spin from PATH' >&2; exit 9\n")
  script(File.join(spinel, "bin/spinel"), <<~SH)
    if [ "$1" = "--version" ]; then echo "spinel #{Road::SPINEL[0, 12]}"; exit 0; fi
    echo "$*" > "#{tmp}/compiler-args"
    if [ -n "$FAKE_MISSING" ]; then echo "spinel: app.rb:1: cannot load such file -- $FAKE_MISSING (require \\"$FAKE_MISSING\\")" >&2; exit 1; fi
    if [ -n "$FAKE_COMPILE_SECONDS" ]; then sleep "$FAKE_COMPILE_SECONDS"; fi
    while [ $# -gt 1 ]; do if [ "$1" = "-o" ]; then echo program > "$2"; fi; shift; done
  SH
  script(File.join(spinel, "bin/spin"), <<~SH)
    echo "spin $* in $(basename "$PWD") offline=$SPIN_OFFLINE allow=$SPIN_ALLOW_NATIVE_BUILD input=$(cat | wc -c | tr -d ' ')" >&2
    echo "progress before the flags"
    if [ -n "$FAKE_SPIN_SECONDS" ]; then sleep "$FAKE_SPIN_SECONDS"; fi
    if [ -n "$FAKE_SPIN_FAIL" ]; then echo "spin: fetch failed" >&2; exit 1; fi
    echo "${FAKE_FLAGS:---strict-require -I /pkgs/bcrypt --rbs '/my app' --link /cache/bcrypt.o}"
  SH

  app = File.join(tmp, "app")
  FileUtils.mkdir_p([File.join(app, "test"), File.join(tmp, "gem/lib")])
  File.write(File.join(app, "Gemfile"), "")
  File.write(File.join(app, "server.rb"), "")
  File.write(File.join(app, "test/app_test.rb"), "")
  manifest = File.join(app, "spin.toml")
  env = { "PATH" => "#{bin}:#{File.dirname(RbConfig.ruby)}:/bin:/usr/bin", "SPINEL_ROOT" => spinel, "HOME" => tmp, "LANG" => "en_US.UTF-8" }
  shown = lambda do |text|
    text.gsub(tmp, "<tmp>").gsub(ROOT, "<road>").gsub(/(?:-I|--rbs) \S*spin-?(?:off|move)\S* /, "")
      .gsub(/(?:-I \S*\bjson-\S* )+/, "-I <gem json> ")
      .gsub(/\([\d.]+ KiB, [\d.]+s, spinel \h+\)/, "(built)")
  end
  build = lambda do |label, *args, entry: "server.rb", **extra|
    FileUtils.rm_f(File.join(tmp, "compiler-args"))
    _, err, status = Open3.capture3(env.merge(extra.transform_keys(&:to_s)), RbConfig.ruby, ROAD_BUILD, entry, "-o", "build/app", *args,
      chdir: app, unsetenv_others: true)
    puts "#{label}: exit #{status.exitstatus}"
    puts shown.call(err).lines.grep_v(/^usage:/).map { |l| "  #{l}" }
    given = File.join(tmp, "compiler-args")
    puts "  compiler: #{File.exist?(given) ? shown.call(File.read(given)) : "not run"}"
  end

  build.call("no manifest")
  File.write(manifest, "[package]\nname = \"app\"\nversion = \"0.0.1\"\n# [dependencies]\n")
  build.call("a manifest that names nothing")
  ["[dependencies]\n", "sources = [\"a.c\"]\n", "[[build]]\n", "[native]\n", "allocator = \"jemalloc\"\n"].each do |line|
    File.write(manifest, line)
    puts "#{line.strip} counts: #{Road::SpinManifest.find(app) == manifest}"
  end
  File.write(manifest, "[dependencies]\nbcrypt = { git = \"https://example.com/bcrypt.git\" }\n")
  build.call("a manifest, -I and compiler flags", "-I", "../gem/lib", "--", "--no-inline-hot")
  build.call("--gem comes after the manifest", "--gem", "json")
  build.call("an entry below the project root", entry: "test/app_test.rb")
  build.call("offline", "--offline")
  build.call("ROAD_OFFLINE", ROAD_OFFLINE: "1")
  build.call("consent to a gem's own build step", "--allow-native-build")

  out = File.join(app, "build/app")
  File.write(out, "previous")
  build.call("spin fails", FAKE_SPIN_FAIL: "1")
  build.call("spin fails offline", "--offline", FAKE_SPIN_FAIL: "1")
  build.call("spin is too slow", "--timeout", "1", FAKE_SPIN_SECONDS: "30")
  build.call("spin and spinel are too slow together", "--timeout", "3", FAKE_SPIN_SECONDS: "2", FAKE_COMPILE_SECONDS: "2")
  build.call("flags with an unquoted space", FAKE_FLAGS: "--strict-require -I /my app")
  build.call("an unknown flag", FAKE_FLAGS: "--strict-require --new-flag x")
  build.call("a gem nobody named", FAKE_MISSING: "bcrypt")
  build.call("a compiler flag that makes no program", "--", "-c")
  File.rename(File.join(spinel, "bin/spin"), File.join(spinel, "bin/spin.old"))
  build.call("no spin beside the compiler")
  puts "last program: #{File.read(out)}, partial file #{File.exist?("#{out}.new") ? "left" : "removed"}"
end
