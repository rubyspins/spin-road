# road db migrate, on CRuby: the starter's own `server.rb migrate` run in the app's bundle
# (a path with spaces), a second run that changes nothing, the app's database variable,
# a failing migration and the app's exit status passed through, and the layouts it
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

    # Ruby 3.3 labels frames `rescue in exec', 3.4 'Spinoff::SQLite#exec': keep the message.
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
