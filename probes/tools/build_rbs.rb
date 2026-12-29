# road-build gem sig/ discovery and --rbs forwarding (lib/road/build.rb, bin/road-build):
# spin-road/sig, bundled spin-off/sig when present, --gem NAME's sig/ when it contains .rbs
# files, deduplication against spin flags and user -- --rbs flags, and --no-rbs opt-out.
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/road/version"
require_relative "../../lib/road/build"

ROOT = File.expand_path("../..", __dir__)
ROAD_BUILD = File.join(ROOT, "bin/road-build")

def script(path, text)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, "#!/bin/sh\n#{text}")
  File.chmod(0o755, path)
end

Dir.mktmpdir("road-build-rbs") do |base|
  tmp = File.realpath(base)

  # Unit checks for Road::Build.gem_rbs_dir and Road::Build.rbs_flags.
  g_with = File.join(tmp, "g_with")
  g_nested = File.join(tmp, "g_nested")
  g_empty = File.join(tmp, "g_empty")
  g_none = File.join(tmp, "g_none")
  FileUtils.mkdir_p([File.join(g_with, "sig"), File.join(g_nested, "sig/sub"), File.join(g_empty, "sig"), g_none])
  File.write(File.join(g_with, "sig/a.rbs"), "class A\nend\n")
  File.write(File.join(g_nested, "sig/sub/b.rbs"), "class B\nend\n")
  link_sig = File.join(tmp, "sig_link")
  File.symlink(File.join(g_with, "sig"), link_sig)

  puts "gem_rbs_dir with: #{Road::Build.gem_rbs_dir(g_with) == File.join(g_with, "sig")}"
  puts "gem_rbs_dir nested: #{Road::Build.gem_rbs_dir(g_nested) == File.join(g_nested, "sig")}"
  puts "gem_rbs_dir empty: #{Road::Build.gem_rbs_dir(g_empty).nil?}"
  puts "gem_rbs_dir none: #{Road::Build.gem_rbs_dir(g_none).nil?}"

  flags = Road::Build.rbs_flags(
    [File.join(g_with, "sig"), link_sig, File.join(g_nested, "sig")],
    ["-I", "/x", "--rbs", File.join(g_nested, "sig")]
  )
  puts "rbs_flags dedup: #{flags.map { |f| f.sub(tmp, "<tmp>") }.join(" ")}"
  flags_eq = Road::Build.rbs_flags([File.join(g_with, "sig")], ["--rbs=#{link_sig}"])
  puts "rbs_flags dedup=: #{flags_eq.empty?}"

  # Fake gem home with two gems: typed_demo (has sig/) and plain_demo (no sig/).
  gem_home = File.join(tmp, "gems")
  typed_dir = File.join(gem_home, "gems/typed_demo-1.0.0")
  plain_dir = File.join(gem_home, "gems/plain_demo-1.0.0")
  FileUtils.mkdir_p([File.join(gem_home, "specifications"), File.join(typed_dir, "lib"),
                     File.join(typed_dir, "sig"), File.join(plain_dir, "lib")])
  File.write(File.join(typed_dir, "sig/typed_demo.rbs"), "module TypedDemo\nend\n")
  File.write(File.join(gem_home, "specifications/typed_demo-1.0.0.gemspec"), <<~RUBY)
    Gem::Specification.new do |s|
      s.name = "typed_demo"
      s.version = "1.0.0"
      s.summary = "typed demo"
      s.authors = ["test"]
      s.require_paths = ["lib"]
    end
  RUBY
  File.write(File.join(gem_home, "specifications/plain_demo-1.0.0.gemspec"), <<~RUBY)
    Gem::Specification.new do |s|
      s.name = "plain_demo"
      s.version = "1.0.0"
      s.summary = "plain demo"
      s.authors = ["test"]
      s.require_paths = ["lib"]
    end
  RUBY

  spinel = File.join(tmp, "spinel")
  bin = File.join(tmp, "bin")
  script(File.join(bin, "git"), "echo #{Road::SPINEL}\n")
  script(File.join(spinel, "bin/spinel"), <<~SH)
    if [ "$1" = "--version" ]; then echo "spinel #{Road::SPINEL[0, 12]}"; exit 0; fi
    echo "$*" > "#{tmp}/compiler-args"
    while [ $# -gt 1 ]; do if [ "$1" = "-o" ]; then echo program > "$2"; fi; shift; done
  SH
  script(File.join(spinel, "bin/spin"), <<~SH)
    echo "${FAKE_FLAGS:---strict-require --rbs #{File.join(ROOT, "sig")}}"
  SH

  app = File.join(tmp, "app")
  FileUtils.mkdir_p(app)
  File.write(File.join(app, "Gemfile"), "")
  File.write(File.join(app, "server.rb"), "")
  env = {
    "PATH" => "#{bin}:#{File.dirname(RbConfig.ruby)}:/bin:/usr/bin",
    "SPINEL_ROOT" => spinel,
    "GEM_HOME" => gem_home,
    "GEM_PATH" => gem_home,
    "HOME" => tmp,
    "LANG" => "en_US.UTF-8"
  }
  shown = lambda do |text|
    text.gsub(tmp, "<tmp>").gsub(ROOT, "<road>").gsub(/(?:-I|--rbs) \S*spin-?(?:off|move)\S* /, "")
  end
  run_build = lambda do |label, *args, **extra|
    FileUtils.rm_f(File.join(tmp, "compiler-args"))
    _, err, status = Open3.capture3(env.merge(extra.transform_keys(&:to_s)), RbConfig.ruby, ROAD_BUILD,
      "server.rb", "-o", "build/app", *args, chdir: app, unsetenv_others: true)
    given = File.join(tmp, "compiler-args")
    puts "#{label}: exit #{status.exitstatus}"
    puts "  compiler: #{File.exist?(given) ? shown.call(File.read(given)).strip : "not run (#{err.lines.first&.strip})"}"
  end

  run_build.call("default passes road sig")
  run_build.call("typed and plain --gem", "--gem", "typed_demo", "--gem", "plain_demo")
  run_build.call("dedup user --rbs", "--gem", "typed_demo", "--", "--rbs", File.join(typed_dir, "sig"))
  run_build.call("--no-rbs skips gem sigs", "--no-rbs", "--gem", "typed_demo", "--", "--rbs", "/custom/sig")

  File.write(File.join(app, "spin.toml"), "[dependencies]\nfoo = { git = \"https://example.com/foo.git\" }\n")
  run_build.call("dedup spin flags --rbs")
  run_build.call("manifest opt-out", "--no-rbs", "--", "--rbs", "/explicit",
    FAKE_FLAGS: "--strict-require -I /dep/lib --rbs /dep/sig --link -lm")
end
