# road generate resource, on CRuby (developer command, never goes into an app):
# validation of resource names and field types, dry runs, collisions and repeat runs,
# preserving user edits, multiple JSON and --html resources (views, escaping, CSRF),
# rollback on write failure or interrupt, and running generated tests via bin/check.
# Paths have spaces; <tmp> is the scratch dir.
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"
require "digest"
require_relative "../../lib/road/file_batch"
require_relative "../../lib/road/resource_field"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin/road")
SPINOFF = Gem.loaded_specs.fetch("spin-off").full_gem_path

def snapshot(dir)
  Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).sort.reject { |f| f.end_with?(".") || f == "Gemfile.lock" || f.start_with?("build/") || f == "build" || f.end_with?(".sqlite3", ".sqlite3-wal", ".sqlite3-shm") }.map do |f|
    path = File.join(dir, f)
    File.directory?(path) ? "#{f}/" : "#{f}:#{Digest::SHA256.file(path).hexdigest[0, 8]}"
  end
end

# The scratch app's bundle resolves against the gems this probe runs with: CI installs
# them under vendor/bundle, which the environment from before any bundle does not name.
GEM_PATHS = (Gem.path + [Gem.default_dir]).uniq.join(File::PATH_SEPARATOR)

def app_env(app)
  base = defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h
  base.merge("BUNDLE_GEMFILE" => File.join(app, "Gemfile"), "GEM_PATH" => GEM_PATHS,
             "SPINEL_ROOT" => nil, "ROAD_OFFLINE" => "1", "INVENTORY_DB" => nil,
             "XDG_CACHE_HOME" => File.join($tmp, "no cache")) # else a compiler cached on this machine runs
end

def run_road(app, label, *args)
  before = snapshot(app)
  out, err, status = Open3.capture3(app_env(app), RbConfig.ruby, ROAD, *args, chdir: app, unsetenv_others: true)
  changed = snapshot(app) != before
  puts "#{label}: exit #{status.exitstatus}#{changed ? ", files changed" : ", nothing changed"}"
  (out + err).gsub($tmp, "<tmp>").each_line { |line| puts "  #{line.rstrip}" }
end

def starter(dir)
  FileUtils.mkdir_p(dir)
  File.readlines(File.join(ROOT, "examples/starter/FILES"), chomp: true).each do |rel|
    next if rel.empty? || rel.start_with?("#")
    src = File.join(ROOT, "examples/starter", rel)
    dst = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(dst))
    FileUtils.cp(src, dst)
    File.chmod(File.stat(src).mode & 0o777, dst)
  end
  File.write(File.join(dir, "Gemfile"), <<~RUBY)
    gem "spin-road", path: #{ROOT.inspect}
    gem "spin-off", path: #{SPINOFF.inspect}
    gem "sqlite3"
  RUBY
  dir
end

Dir.mktmpdir do |base|
  $tmp = File.realpath(base)
  app = starter(File.join($tmp, "my app"))
  # Add a user edit to app.rb to verify resource generation preserves it.
  File.write(File.join(app, "app.rb"), File.read(File.join(app, "app.rb")).sub("class InventoryApp < Road\n", "class InventoryApp < Road\n  # user edit preserved\n"))

  run_road app, "help", "generate", "resource", "--help"
  run_road app, "missing name", "generate", "resource"
  run_road app, "bad name", "generate", "resource", "Blog-Post", "title:string"
  run_road app, "reserved name", "generate", "resource", "model", "title:string"
  run_road app, "no fields", "generate", "resource", "article"
  run_road app, "bad field spec", "generate", "resource", "article", "title"
  run_road app, "bad field name", "generate", "resource", "article", "Title:string"
  run_road app, "reserved field", "generate", "resource", "article", "id:integer"
  run_road app, "unknown type", "generate", "resource", "article", "title:varchar"
  run_road app, "unknown modifier", "generate", "resource", "article", "title:string:weird"
  run_road app, "duplicate field", "generate", "resource", "article", "title:string", "title:text"
  run_road app, "unknown flag", "generate", "resource", "article", "title:string", "--bogus"
  run_road app, "plural missing value", "generate", "resource", "person", "name:string", "--plural"
  run_road app, "plural invalid", "generate", "resource", "person", "name:string", "--plural", "People-List"
  run_road app, "plural reserved", "generate", "resource", "person", "name:string", "--plural=routes"

  run_road app, "dry run", "generate", "resource", "article", "title:string", "body:text", "--dry-run"
  run_road app, "create article", "generate", "resource", "article", "title:string", "body:text"
  puts "user edit kept: #{File.read(File.join(app, "app.rb")).include?("# user edit preserved")}"

  run_road app, "repeat article", "generate", "resource", "article", "title:string"
  run_road app, "starter table collision", "generate", "resource", "item", "name:string"
  run_road app, "app module collision", "generate", "resource", "inventory", "name:string"

  File.write(File.join(app, "models/tag.rb"), "# existing\n")
  run_road app, "existing destination", "generate", "resource", "tag", "name:string"
  File.delete(File.join(app, "models/tag.rb"))

  run_road app, "second json resource (all types)", "generate", "resource", "note",
           "title:string", "count:integer", "price:float", "published:boolean",
           "published_on:date", "published_at:datetime", "meta:json", "summary:text:optional"
  run_road app, "html resource", "generate", "resource", "comment", "author:string", "body:text", "--html"
  run_road app, "views check after html", "views", "--check"

  # User edits views/layout.erb; a second --html resource must preserve that edit.
  layout = File.join(app, "views/layout.erb")
  File.write(layout, File.read(layout).sub("<main>", "<main data-app=\"custom\">"))
  run_road app, "second html resource (plural -ies)", "generate", "resource", "category", "name:string", "--html"
  puts "layout edit kept: #{File.read(layout).include?('data-app="custom"')}"
  run_road app, "views check after second html", "views", "--check"

  run_road app, "irregular plural (--plural)", "generate", "resource", "person", "name:string", "--plural", "people"

  run_road app, "migrate all", "db", "migrate"
  run_road app, "road test passes", "test"

  # Break one generated assertion and verify road test fails.
  test_file = File.join(app, "test/articles_test.rb")
  original_test = File.read(test_file)
  File.write(test_file, original_test.sub("check \"create\", created.status, 201", "check \"create\", created.status, 200"))
  run_road app, "broken generated assertion", "test"
  File.write(test_file, original_test)

  # Rollback on unwritable directory (partial write prevention).
  File.chmod(0o555, File.join(app, "routes"))
  run_road app, "unwritable routes dir rolls back", "generate", "resource", "box", "label:string"
  File.chmod(0o755, File.join(app, "routes"))

  # Unsupported app.rb layout.
  bad_app = starter(File.join($tmp, "bad app"))
  File.write(File.join(bad_app, "app.rb"), "# not a Road app\n")
  run_road bad_app, "unsupported app.rb", "generate", "resource", "article", "title:string"

  # Direct FileBatch rollback on simulated Interrupt and concurrent file modification.
  rb_dir = File.join($tmp, "batch rollback")
  FileUtils.mkdir_p(rb_dir)
  existing = File.join(rb_dir, "keep.rb")
  File.write(existing, "original\n")
  before_rb = snapshot(rb_dir)
  batch = Road::FileBatch.new
  batch.mkdir(File.join(rb_dir, "sub"))
  batch.create(File.join(rb_dir, "sub/new.rb"), "hello\n")
  batch.replace(existing, "stale\n", "updated\n")
  begin
    batch.commit
    puts "batch changed: unexpected success"
  rescue Road::FileBatch::Changed
    puts "batch changed rollback clean: #{snapshot(rb_dir) == before_rb}"
  end

  # Simulated Interrupt after first rename: must restore replaced file and delete created files.
  other = File.join(rb_dir, "second.rb")
  File.write(other, "two\n")
  before_int = snapshot(rb_dir)
  int_batch = Road::FileBatch.new
  int_batch.mkdir(File.join(rb_dir, "sub2"))
  int_batch.create(File.join(rb_dir, "sub2/new.rb"), "hello\n")
  int_batch.replace(existing, "original\n", "changed\n")
  int_batch.replace(other, "wrong-to-fail\n", "changed2\n")
  begin
    int_batch.commit
    puts "batch multi-replace: unexpected success"
  rescue Road::FileBatch::Changed
    puts "batch multi-replace rollback clean: #{snapshot(rb_dir) == before_int && File.read(existing) == "original\n"}"
  end

  # Column descriptor round-trip (matches Spinoff::ModelColumn attributes).
  col_struct = Struct.new(:name, :type, :null, :default, :limit)
  puts "descriptor required+limit: #{Road::ResourceField.column_declaration(col_struct.new("code", :string, false, nil, 16))}"
  puts "descriptor default+bool: #{Road::ResourceField.column_declaration({name: "published", type: :boolean, null: false, default: false, limit: nil})}"
  puts "descriptor default string limit omitted: #{Road::ResourceField.column_declaration({name: "title", type: :string, null: true, default: nil, limit: 255})}"
  puts "descriptor migration default: #{Road::ResourceField.from_descriptor({name: "qty", type: :integer, null: false, default: 0, limit: nil}).migration_line}"
end
