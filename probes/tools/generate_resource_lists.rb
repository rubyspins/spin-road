# road generate resource --filter and --sort, on CRuby (developer command, never goes into an
# app): what it refuses, the code it writes, and the generated tests. bin/cli-check builds such
# resources natively. <tmp> is the scratch dir.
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
  out.gsub(TMP, "<tmp>").each_line { |line| puts "  #{line.rstrip}" }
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

def resource(app, label, name, *)
  generate(app, label, "resource", name, "title:string", "year:integer", "published:boolean", "out_on:date", "notes:text:optional", *)
end

app = starter("my app")
resource app, "no names", "book", "--filter"
resource app, "an option for a name", "book", "--sort", "--html"
resource app, "a field that is not there", "book", "--filter", "title,colour"
resource app, "a filter on text", "book", "--filter=notes"
resource app, "an order by text", "book", "--sort=notes"
generate app, "a filter that the list needs itself", "resource", "book", "page:integer", "--filter", "page"
generate app, "accounts", "authentication"
all = ["--filter", "title,year,published,out_on", "--sort", "title,year,published"]
resource app, "JSON", "book", *all
resource app, "HTML", "film", "--html", *all
resource app, "owner, JSON", "note", "--access", "owner", "--filter=published", "--sort=title"
resource app, "owner, HTML", "poem", "--access", "owner", "--html", "--filter", "year", "--sort", "year"
resource app, "only an order", "plan", "--sort", "title"
resource app, "only a filter", "memo", "--html", "--filter", "title"
puts File.read(File.join(app, "db/migrations/005_create_notes.rb"))[/^  schema.*^end/m]
puts File.read(File.join(app, "models/book.rb"))[/^  # Narrows.*?^  end/m]
puts File.read(File.join(app, "routes/books.rb"))[/^  get "" do.*?^  end/m]
puts File.read(File.join(app, "routes/poems.rb"))[/^  get "" do.*?^  end/m]
puts File.read(File.join(app, "views/films/index.erb"))
run app, "views are compiled", ROAD, "views", "--check"
run app, "tests", ROAD, "test"
