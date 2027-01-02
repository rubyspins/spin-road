# The AGENTS.md of a new app, on CRuby: every guide and section it names is in the packaged gem,
# and every command it gives works, in the order of the table. bin/cli-check looks for the guides
# in an installed gem. <tmp> is the scratch dir.
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin/road")
SPINOFF = Gem.loaded_specs.fetch("spin-off").full_gem_path
TMP = File.realpath(Dir.mktmpdir)
at_exit { FileUtils.remove_entry(TMP) }
GEM_PATHS = (Gem.path + [Gem.default_dir]).uniq.join(File::PATH_SEPARATOR)

def files(app)
  Dir.glob("**/*", File::FNM_DOTMATCH, base: app).select { |f| File.file?(File.join(app, f)) && !f.start_with?("build/") && f != "Gemfile.lock" }
    .to_h { |f| [f, File.binread(File.join(app, f))] }
end

def run(app, label, *command, env: {})
  base = defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h
  env = base.merge("BUNDLE_GEMFILE" => File.join(app, "Gemfile"), "GEM_PATH" => GEM_PATHS, "SPINEL_ROOT" => nil, "ROAD_OFFLINE" => "1",
    "INVENTORY_DB" => nil, "XDG_CACHE_HOME" => File.join(TMP, "no cache")).merge(env)
  before = files(app)
  out, status = Open3.capture2e(env, RbConfig.ruby, *command, chdir: app, unsetenv_others: true)
  puts "#{label}: exit #{status.exitstatus}, #{files(app) == before ? "nothing" : "files"} changed"
  out.gsub(TMP, "<tmp>").gsub(/\b\h{12}\b/, "<commit>").each_line { |line| puts "  #{line.rstrip}" }
end

def generate(app, label, what = "password-reset", *, **) = run(app, label, ROAD, "generate", what, *, **)

def starter(name)
  dir = File.join(TMP, name)
  File.readlines(File.join(ROOT, "examples/starter/FILES"), chomp: true).each do |rel|
    next if rel.empty? || rel.start_with?("#")

    FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
    FileUtils.cp(File.join(ROOT, "examples/starter", rel), File.join(dir, rel))
  end
  File.write(File.join(dir, "Gemfile"), <<~RUBY)
    gem "spin-road", path: #{ROOT.inspect}
    gem "spin-off", path: #{SPINOFF.inspect}
    gem "sqlite3"
  RUBY
  dir
end

def edit(app, file, from, to)
  path = File.join(app, file)
  File.write(path, File.read(path).sub(from) { to })
end

GUIDE = File.read(File.join(ROOT, "examples/starter/AGENTS.md"))
packaged = Dir.chdir(ROOT) { Gem::Specification.load("spin-road.gemspec").files }
named = GUIDE.scan(%r{docs/[\w-]+\.md}).uniq
puts "Road's part is the whole file: #{GUIDE.start_with?("<!-- road:start -->\n") && GUIDE.end_with?("\n<!-- road:end -->\n")}"
puts "guides named: #{named.size}, missing from the gem: #{named - packaged}"
puts "guides in the gem: #{packaged.grep(%r{\Adocs/}).map { |file| File.basename(file, ".md") }.sort.join(" ")}"
spinoff = GUIDE.scan(/Spinoff's `([\w-]+\.md)`|and `([\w-]+\.md)` for lists/).flatten.compact.uniq
puts "Spinoff guides named: #{spinoff.size}, missing: #{spinoff.reject { |file| File.file?(File.join(SPINOFF, "docs", file)) }}"
broken = packaged.grep(%r{\Adocs/}).reject { |file| File.file?(File.join(ROOT, file)) }
puts "packaged guides that do not exist: #{broken}"

# The pages of recipes show the code that their probes run, line by line.
{ "recipes" => "recipes", "recipes-controllers" => "recipes_controllers" }.each do |page, probe|
  tested = ["probes/fixtures/recipes/library.rb", "probes/fixtures/recipes/requests.rb", "probes/api/#{probe}.rb"]
    .flat_map { |file| File.readlines(File.join(ROOT, file), encoding: "UTF-8").map(&:strip) }
  shown = File.read(File.join(ROOT, "docs/#{page}.md"), encoding: "UTF-8").scan(/^```ruby\n(.*?)^```$/m).flatten.flat_map(&:lines).map(&:strip)
  puts "#{page}: #{shown.size > 80 ? "shown" : "too few"}, lines that no probe runs: #{shown - tested}"
end

commands = GUIDE.scan(/`bundle exec road ([^`]+)`/).flatten.uniq
app = starter("my app")
commands.each do |command|
  words = command.split
  next run(app, "help #{words.first}", ROAD, "help", words.first) if %w[server setup].include?(words.first) || command == "verify"

  run app, command, ROAD, *words, env: { "INVENTORY_DB" => File.join(TMP, "app.sqlite3") }
end

# Whatever the app is called, the guide is the same. Only road agents writes to it again.
%w[bookstore tea_shop].each do |name|
  run TMP, "road new #{name}", ROAD, "new", name, env: { "BUNDLE_GEMFILE" => nil }
  puts "  the same guide: #{File.read(File.join(TMP, name, "AGENTS.md")) == GUIDE}"
end
other = File.join(TMP, "by hand")
FileUtils.mkdir_p(other)
File.write(File.join(other, "Gemfile"), "")
run other, "agents", ROAD, "agents"
puts "  the same guide: #{File.read(File.join(other, "AGENTS.md")) == GUIDE}"
File.write(File.join(app, "AGENTS.md"), "My own rules\n")
generate app, "with a guide of its own", "password-reset"
puts "  my guide: #{File.read(File.join(app, "AGENTS.md"))}"
