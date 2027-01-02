# road generate resource --controller, on CRuby: the files it writes, a second one beside a
# resource with blocks, pages, access and lists, and the generated tests. <tmp> is the scratch dir.
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"

ROOT = File.expand_path("../..", __dir__)
SPINOFF = Gem.loaded_specs.fetch("spin-off").full_gem_path
GEM_PATHS = (Gem.path + [Gem.default_dir]).uniq.join(File::PATH_SEPARATOR)

def run_road(app, label, *args)
  tmp = File.dirname(app)
  env = (defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h).merge("BUNDLE_GEMFILE" => "#{app}/Gemfile", "GEM_PATH" => GEM_PATHS,
    "RUBYLIB" => "#{ROOT}/lib:#{SPINOFF}/lib", "SPINEL_ROOT" => nil, "ROAD_OFFLINE" => "1", "INVENTORY_DB" => nil,
    "XDG_CACHE_HOME" => "#{tmp}/no cache")
  out, status = Open3.capture2e(env, RbConfig.ruby, "#{ROOT}/bin/road", *args, chdir: app, unsetenv_others: true)
  puts "#{label}: exit #{status.exitstatus}"
  out.gsub(tmp, "<tmp>").each_line { |line| puts "  #{line.rstrip}" }
end

def print_file(app, path) = puts("--- #{path}", File.read("#{app}/#{path}"))

Dir.mktmpdir do |base|
  app = "#{File.realpath(base)}/my app"
  File.readlines("#{ROOT}/examples/starter/FILES", chomp: true).each do |file|
    next if file.empty? || file.start_with?("#")

    FileUtils.mkdir_p(File.dirname("#{app}/#{file}"))
    FileUtils.cp("#{ROOT}/examples/starter/#{file}", "#{app}/#{file}")
  end
  File.write("#{app}/Gemfile", "gem \"spin-road\", path: #{ROOT.inspect}\ngem \"spin-off\", path: #{SPINOFF.inspect}\ngem \"sqlite3\"\n")

  run_road app, "access without accounts", "generate", "resource", "book", "title:string", "--controller", "--access", "owner"
  run_road app, "a name that the pages use", "generate", "resource", "form", "title:string", "--controller", "--html"
  run_road app, "dry run", "generate", "resource", "book", "title:string", "pages:integer:optional", "--controller", "--dry-run"
  run_road app, "create", "generate", "resource", "book", "title:string", "pages:integer:optional", "--controller"
  %w[controllers/application_controller.rb controllers/books_controller.rb models/book.rb].each { |path| print_file(app, path) }
  run_road app, "again", "generate", "resource", "book", "title:string", "--controller"
  run_road app, "every type", "generate", "resource", "person", "name:string", "age:integer", "height:float", "active:boolean",
    "born_on:date", "seen_at:datetime", "meta:json", "notes:text:optional", "--plural", "people", "--controller"
  run_road app, "with blocks", "generate", "resource", "tag", "name:string"
  puts File.read("#{app}/app.rb").lines.grep(/require|resources|mount/)
  puts File.read("#{app}/controllers/people_controller.rb").lines.grep(/expect/)
  run_road app, "lists", "generate", "resource", "city", "name:string", "size:integer", "--controller", "--filter", "size", "--sort", "name"
  run_road app, "accounts", "generate", "authentication"
  run_road app, "own pages", "generate", "resource", "note", "title:string", "done:boolean", "--controller", "--html",
    "--access", "owner", "--filter", "done", "--sort", "title"
  run_road app, "own records", "generate", "resource", "memo", "title:string", "--controller", "--access", "owner"
  run_road app, "shared records", "generate", "resource", "plan", "title:string", "--controller", "--access", "signed-in"
  %w[controllers/notes_controller.rb views/notes/index.erb views/notes/show.erb views/notes/new.erb views/notes/edit.erb
     views/layouts/application.erb controllers/memos_controller.rb].each { |path| print_file(app, path) }
  puts File.read("#{app}/app.rb")[%r{^  mount "/session".*?(?=^  not_found)}m]
  run_road app, "routes", "routes"
  run_road app, "migrate", "db", "migrate"
  run_road app, "test", "test"
end
