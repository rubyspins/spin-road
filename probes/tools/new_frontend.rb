# frozen_string_literal: true

# Probes `road new --frontend NAME` optional-gem adapter loading without requiring Node.
require "fileutils"
require "open3"
require "tmpdir"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin", "road")

def run_road(*args, env: {}) = Open3.capture3(env, RbConfig.ruby, ROAD, *args)

Dir.mktmpdir("road-frontend-probe") do |tmp|
  help_out, _, help_st = run_road("help", "new")
  puts "help: #{help_st.exitstatus} has_flag=#{help_out.include?("--frontend NAME")}"

  _, bad_err, bad_st = run_road("new", "bookstore", "--frontend", "Bad!", "--path", tmp)
  puts "bad_name: #{bad_st.exitstatus} msg=#{bad_err.include?("--frontend needs a lowercase name")} clean=#{Dir.empty?(tmp)}"

  _, miss_err, miss_st = run_road("new", "bookstore", "--frontend", "nope", "--path", tmp)
  puts "missing_gem: #{miss_st.exitstatus} hint=#{miss_err.include?("gem install spin-nope")} clean=#{Dir.empty?(tmp)}"

  # Mock optional frontend gem on RUBYLIB (spin_demo -> SpinDemo::RoadFrontend)
  plugin_lib = File.join(tmp, "plugin_lib")
  plugin_tpl = File.join(tmp, "plugin_tpl")
  FileUtils.mkdir_p(File.join(plugin_lib, "spin_demo"))
  FileUtils.mkdir_p(plugin_tpl)
  File.write(File.join(plugin_tpl, ".gitignore"), "build/\nfrontend/node_modules/\n")
  File.write(File.join(plugin_tpl, "package.json"), "{\"name\":\"inventory-frontend\"}\n")
  File.write(File.join(plugin_tpl, "lock.yaml"), "# verbatim inventory lock\n")
  File.write(File.join(plugin_lib, "spin_demo", "road_frontend.rb"), <<~RUBY)
    module SpinDemo
      module RoadFrontend
        TPL = #{plugin_tpl.inspect}
        def self.entries
          [
            {path: ".gitignore", source: File.join(TPL, ".gitignore"), verbatim: false},
            {path: "frontend/package.json", source: File.join(TPL, "package.json"), verbatim: false},
            {path: "frontend/lock.yaml", source: File.join(TPL, "lock.yaml"), verbatim: true}
          ]
        end
        def self.next_steps(dest)
          ["next: demo ready in " + File.basename(dest)]
        end
      end
    end
  RUBY

  env = { "RUBYLIB" => [plugin_lib, ENV["RUBYLIB"]].compact.join(File::PATH_SEPARATOR) }
  spaced = File.join(tmp, "my apps")
  FileUtils.mkdir_p(spaced)

  dry_out, _, dry_st = run_road("new", "bookstore", "--frontend", "demo", "--path", spaced, "--dry-run", env:)
  puts "dry_run: #{dry_st.exitstatus} has_fe=#{dry_out.include?("frontend/package.json")} has_manifest=#{dry_out.include?("road.frontend.json")} exists=#{File.exist?(File.join(
    spaced, "bookstore"
))}"

  gen_out, _, gen_st = run_road("new", "bookstore", "--frontend=demo", "--path", spaced, env:)
  app = File.join(spaced, "bookstore")
  gi = File.read(File.join(app, ".gitignore"))
  pkg = File.read(File.join(app, "frontend", "package.json"))
  lock = File.read(File.join(app, "frontend", "lock.yaml"))
  manifest = File.read(File.join(app, "road.frontend.json"))
  app_rb = File.read(File.join(app, "app.rb"))
  puts "generate: #{gen_st.exitstatus} overlay=#{gi.include?("frontend/node_modules/")} rendered=#{pkg.include?("bookstore-frontend")} verbatim=#{lock.include?("verbatim inventory lock")} manifest=#{manifest.include?('"adapter": "demo"')} assets=#{app_rb.include?('require "road/assets"') && app_rb.include?('assets name: "bookstore"')} next=#{gen_out.include?("next: demo ready in bookstore")}"

  _, col_err, col_st = run_road("new", "bookstore", "--frontend", "demo", "--path", spaced, env:)
  puts "collision: #{col_st.exitstatus} msg=#{col_err.include?("exists already")}"

  _, _, def_st = run_road("new", "plain", "--path", spaced, env:)
  plain_app_rb = File.read(File.join(spaced, "plain", "app.rb"))
  puts "default: #{def_st.exitstatus} no_fe=#{!File.exist?(File.join(spaced, "plain",
    "frontend"))} no_manifest=#{!File.exist?(File.join(spaced, "plain", "road.frontend.json"))} no_assets=#{!plain_app_rb.include?("road/assets")}"

  # Exactly this road and its spin-off and spin-move, not the versions in the starter's own Gemfile.
  require_relative "../../lib/road/version"
  gems = File.readlines(File.join(spaced, "plain", "Gemfile")).grep(/spin-/).map(&:strip)
  own = [%(gem "spin-road", "#{Road::VERSION}"), %(gem "spin-off", "#{Road::SPINOFF}"), %(gem "spin-move", "#{Road::SPIN_MOVE}", require: false)]
  puts "gemfile: own_versions=#{gems == own}"
end
