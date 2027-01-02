# How long road verify gives native builds, and that none outlives it, with a fake compiler
# (CRuby only; no Spinel needed). bin/cli-check runs road verify with the real one.
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/road/version"

ROOT = File.expand_path("../..", __dir__)
TMP = File.realpath(Dir.mktmpdir)
at_exit { FileUtils.remove_entry(TMP) }

def write(path, text, mode = 0o644)
  path = File.join(TMP, path)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, text)
  File.chmod(mode, path)
end

def written(name) = File.read(File.join(TMP, name)).strip

write "app/app.rb", ""
write "app/server.rb", "puts 1\n"
write "app/Gemfile", "gem \"spin-road\", path: #{ROOT.inspect}\n"
write "app/test/app_test.rb", "puts \"app_test: all checks pass\"\n"
write "app/bin/check", File.read(File.join(ROOT, "examples/starter/bin/check")), 0o755
write "path/git", "#!/bin/sh\necho #{Road::SPINEL}\n", 0o755
write "spinel/bin/spinel", <<~SH, 0o755
  #!/bin/sh
  if [ "$1" = "--version" ]; then echo "spinel #{Road::SPINEL[0, 12]}"; exit 0; fi
  echo "$ROAD_BUILD_TIMEOUT" > #{TMP}/limit
  if [ -n "$SLOW" ]; then sleep 60 & echo $! > #{TMP}/compiler; wait; fi
  while [ $# -gt 1 ]; do if [ "$1" = "-o" ]; then printf '#!/bin/sh\\n' > "$2"; chmod +x "$2"; fi; shift; done
SH

ENVIRONMENT = (defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h).merge(
  "BUNDLE_GEMFILE" => File.join(TMP, "app/Gemfile"), "SPINEL_ROOT" => File.join(TMP, "spinel"),
  "GEM_PATH" => (Gem.path + [Gem.default_dir]).uniq.join(File::PATH_SEPARATOR),
  "PATH" => "#{TMP}/path:#{ENV.fetch("PATH")}", "ROAD_BUILD_TIMEOUT" => nil
)

def verify(label, *arguments, **env)
  env = ENVIRONMENT.merge(env.transform_keys(&:to_s))
  out, status = Open3.capture2e(env, RbConfig.ruby, File.join(ROOT, "bin/road"), "verify", *arguments,
    chdir: File.join(TMP, "app"), unsetenv_others: true)
  puts "#{label}: exit #{status.exitstatus}", out.gsub(TMP, "<tmp>").lines.drop_while { |line| !line.start_with?("native") }
  puts "  each build had #{written("limit")} seconds"
end

def alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH
  false
end

verify "usual"
verify "more time", "--timeout", "2000"
verify "a limit for each build", ROAD_BUILD_TIMEOUT: "70"
verify "a compiler that takes too long", "--timeout", "8", SLOW: "1"
puts "  the compiler is #{alive?(written("compiler").to_i) ? "still running" : "gone"}"
