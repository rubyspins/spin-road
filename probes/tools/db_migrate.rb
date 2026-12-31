# road db migrate, on CRuby: the starter's own `server.rb migrate` run in the app's bundle
# (a path with spaces), a second run that changes nothing, the app's database variable,
# a seed (twice, failing and in production), a failing migration and the app's exit status passed through, and the layouts it
# refuses. <tmp> is the scratch dir.
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin/road")
SPINOFF = Gem.loaded_specs.fetch("spin-off").full_gem_path

# road runs outside this probe's bundle, as from a shell, and the scratch app's bundle
# resolves against the gems this probe runs with (CI installs them under vendor/bundle).
GEM_PATHS = (Gem.path + [Gem.default_dir]).uniq.join(File::PATH_SEPARATOR)

def road(app, label, *args, env: {})
  base = defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h
  env = base.merge("GEM_PATH" => GEM_PATHS, "INVENTORY_DB" => nil).merge(env)
  out, err, status = Open3.capture3(env, RbConfig.ruby, ROAD, *args, chdir: app, unsetenv_others: true)
  puts "#{label}: exit #{status.exitstatus}"
  (out + err).gsub($tmp, "<tmp>").each_line do |line|
    next if line.match?(/^\s+from /) # a backtrace's paths vary by machine

    puts "  #{line.rstrip.gsub(%r{/\S+/(gems|lib/ruby)/\S+?:\d+:in [`'][^']*': }, "<gem>: ")}"
  end
end

def starter(dir)
  FileUtils.mkdir_p(dir)
  %w[app.rb server.rb db/migrations.rb db/migrations/001_create_items.rb].each do |rel|
    FileUtils.mkdir_p(File.join(dir, File.dirname(rel)))
    FileUtils.cp(File.join(ROOT, "examples/starter", rel), File.join(dir, rel))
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
  road app, "help", "help", "db"
  road app, "no subcommand", "db"
  road app, "unknown subcommand", "db", "rollback"
  road app, "migrate", "db", "migrate"
  road app, "again: nothing to apply", "db", "migrate"
  road app, "another database", "db", "migrate", env: { "INVENTORY_DB" => "other db.sqlite3" }
  puts "  other db.sqlite3 exists: #{File.exist?(File.join(app, "other db.sqlite3"))}"

  road app, "seed without db/seeds.rb", "db", "seed"
  File.write(File.join(app, "db/seeds.rb"), <<~RUBY)
    require_relative "../app"

    items = Inventory.db[:items]
    [["Pen", 3], ["Ink", 1]].each do |name, quantity|
      items.insert(name:, quantity:) if items.where(name:).empty?
    end
    puts "\#{items.count} items"
  RUBY
  road app, "seed", "db", "seed"
  road app, "seed again: no duplicates", "db", "seed"
  road app, "seed another database", "db", "seed", env: { "INVENTORY_DB" => "other db.sqlite3" }
  road app, "seed in production", "db", "seed", env: { "RACK_ENV" => "Production" }
  road app, "seed with an argument", "db", "seed", "--force"
  File.write(File.join(app, "db/seeds.rb"), <<~RUBY)
    require_relative "../app"

    Inventory.db.transaction do
      Inventory.db[:items].insert(name: "Lost", quantity: 1)
      raise "no more ink"
    end
  RUBY
  road app, "a failing seed", "db", "seed"
  File.write(File.join(app, "db/seeds.rb"), <<~RUBY)
    require_relative "../app"
    puts Inventory.db[:items].select_map(:name).join(", ")
    exit 5
  RUBY
  road app, "the seed's exit status, with the failed seed undone", "db", "seed"
  road $tmp, "seed outside an app", "db", "seed"

  File.write(File.join(app, "db/migrations/002_broken.rb"), <<~RUBY)
    Spinoff.migration(2) do |schema|
      schema.add_column(:nowhere, :x, :string)
    end
  RUBY
  File.write(File.join(app, "db/migrations.rb"), %(require_relative "migrations/002_broken"\n), mode: "a")
  road app, "a failing migration", "db", "migrate"

  status = File.join($tmp, "status")
  FileUtils.mkdir_p(status)
  File.write(File.join(status, "Gemfile"), "")
  File.write(File.join(status, "server.rb"), <<~RUBY)
    # cli.command("migrate", ...) in a real app; this one only reports and fails.
    puts "migrate called with \#{ARGV.inspect}"
    exit 7
  RUBY
  road status, "the app's exit status", "db", "migrate"

  road $tmp, "no server.rb", "db", "migrate"
  bare = File.join($tmp, "no migrate")
  FileUtils.mkdir_p(bare)
  File.write(File.join(bare, "server.rb"), "puts 'serving'\n")
  File.write(File.join(bare, "Gemfile"), "")
  road bare, "server.rb without migrate", "db", "migrate"
  File.write(File.join(bare, "server.rb"), %(cli.command("migrate", "Apply") { 0 }\n))
  File.delete(File.join(bare, "Gemfile"))
  road bare, "no Gemfile", "db", "migrate"
end
