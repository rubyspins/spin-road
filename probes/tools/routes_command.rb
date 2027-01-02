# road routes, on CRuby: named and unnamed routes, one path with several methods, mounted
# and optional routes, JSON, an app without routes, and the entries it refuses.
require "json"
require "stringio"
require "tmpdir"
require_relative "../../lib/road"
require_relative "../../lib/road/optional_routes"
require_relative "../../lib/road/routes_command"
require_relative "../../lib/road/paths_command"

def routes(label, *argv, command: Road::RoutesCommand, name: "road routes")
  out = StringIO.new
  err = StringIO.new
  code = command.run(argv, name, out, err)
  puts "#{label}: exit #{code}"
  (out.string + err.string).each_line { |line| puts "  #{line.rstrip}" }
  out.string
end

Dir.mktmpdir do |dir|
  Dir.chdir(dir) do
    routes "no app.rb"
    File.write("app.rb", <<~RUBY)
      class RoutesProbeItems < Road
        get "", as: :items do text "list" end
        post "" do text "add" end
        get "/:id(int)", as: :item do |id| text id.to_s end
        delete "/:id(int)" do |id| text id.to_s end
      end

      class RoutesProbeApp < Road
        get "/" do text "home" end
        get "/archive(/:year(int))", as: :archive do |year| text year.to_s end
        mount "/items", RoutesProbeItems
      end
    RUBY
    routes "app.rb, with a mounted app"
    json = routes("json", "--json")
    puts "  parsed: #{JSON.parse(json).length} routes, unnamed is #{JSON.parse(json).first["name"].inspect}"
    routes "one class", "--app", "RoutesProbeItems", "app.rb"
    routes "not a Road class", "--app=String"
    routes "no such class", "--app", "RoutesProbeMissing"
    routes "road paths takes the app that mounts", "app.rb", command: Road::PathsCommand, name: "road paths"
    puts "  helpers: #{File.read("paths.rb").scan(/self\.(\w+)/).flatten.join(" ")}"

    Dir.mkdir("lib")
    File.write("lib/inner.rb", "class RoutesProbeElsewhere < Road\n  get(\"/b\") { text \"b\" }\nend\n")
    gem = "instance_eval('get(\"/gem\") { nil }', '/gems/some_gem.rb', 7)"
    File.write("files.rb", "require_relative \"lib/inner\"\nclass RoutesProbeFiles < Road\n  #{gem}\n  mount \"/in\", RoutesProbeElsewhere\nend\n")
    routes "several files, and a route from a gem", "--app", "RoutesProbeFiles", "files.rb"

    File.write("only_mounts.rb", <<~RUBY)
      class RoutesProbeInner < Road
        get "/a" do text "a" end
      end

      class RoutesProbeOuter < Road
        mount "/outer", RoutesProbeInner
      end
    RUBY
    routes "an app that only mounts another", "only_mounts.rb"

    File.write("empty.rb", "class RoutesProbeEmpty < Road\nend\n")
    routes "no routes", "empty.rb"
    routes "no routes, json", "--json", "--app", "RoutesProbeEmpty", "empty.rb"

    File.write("two.rb", <<~RUBY)
      class RoutesProbeOne < Road
        get("/one") { text "1" }
      end

      class RoutesProbeTwo < Road
        get("/two") { text "2" }
      end
    RUBY
    routes "two apps", "two.rb"
    File.write("exits.rb", "exit 3\n")
    routes "an entry that exits", "exits.rb"
    File.write("raises.rb", "raise 'no database here'\n")
    routes "an entry that raises", "raises.rb"

    Dir.mkdir("controllers")
    File.write("controllers/books_controller.rb", <<~RUBY)
      class BooksController < Road::Controller
        def index = nil

        def update = nil
      end
    RUBY
    File.write("controllers.rb", <<~RUBY)
      require_relative "controllers/books_controller"
      class RoutesProbeBooks < Road
        resources :books, only: %i[index update]
      end

      class RoutesProbeLibrary < Road
        get("/", as: :home) { text "home" }
        get "/latest", to: "books#index", as: :latest
        mount "/library", RoutesProbeBooks
      end
    RUBY
    require_relative "../../lib/road/controllers"
    routes "controllers", "controllers.rb"
    routes "controllers, json", "--json", "--app", "RoutesProbeBooks", "controllers.rb"
    File.write("requires.rb", "require 'routes_probe_missing_gem'\n")
    routes "an entry with a missing gem", "requires.rb"
  end
end
routes "unknown option", "--bogus"
routes "two entries", "a.rb", "b.rb"
