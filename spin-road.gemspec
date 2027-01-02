require_relative "lib/road/version"

# The gem is spin-road. The class (Road), the require ("road") and the commands stay road.
Gem::Specification.new do |s|
  s.name = "spin-road"
  s.version = Road::VERSION
  s.summary = "Spin Road: a small web framework that runs on CRuby and compiles to a native binary with Spinel"
  s.description = "Routes, filters, JSON, cookies, sessions, CORS, uploads and an HTTP/1.1 server, written " \
                  "without metaprogramming so one app runs on Rack under CRuby and builds into one native " \
                  "executable with Spinel (bin/road-build). Road::SQLite needs the spin-off gem."
  s.authors = ["Spin Road contributors"]
  s.license = "MIT"
  s.homepage = "https://github.com/rubyspins/spin-road"
  s.metadata = { "changelog_uri" => "https://github.com/rubyspins/spin-road/blob/main/CHANGELOG.md",
                "source_code_uri" => "https://github.com/rubyspins/spin-road",
                "rubygems_mfa_required" => "true" }
  # road new copies the starter's files, as its FILES list names them.
  starter = File.readlines(File.join(__dir__, "examples/starter/FILES"), chomp: true)
    .reject { |line| line.empty? || line.start_with?("#") }.map { |file| "examples/starter/#{file}" }
  delivery = Dir["examples/delivery/*"] # road new --ci and --docker
  # The guides that an app's AGENTS.md names, for people and agents without a connection.
  guides = Dir["docs/*.md"] - ["docs/benchmarks.md"]
  s.files = Dir["lib/**/*.rb", "road/*.rb", "sig/**/*.rbs"] + ["spin.toml", "road.rb", "spin-road.rb"] +
            ["bin/road", "bin/road-build", "bin/road-views", "README.md", "CHANGELOG.md", "LICENSE",
             "examples/starter/FILES"] + starter + delivery + guides
  s.bindir = "bin"
  s.executables = %w[road road-build road-views]
  s.required_ruby_version = ">= 3.4"
  # Reads config.ru before a native build. Not a default gem since Ruby 4.1.
  s.add_dependency "prism", ">= 0.19"
  # Optional: road/sqlite requires "spinoff/sqlite". Apps that use it add gem "spin-off" (Road::SPINOFF).
end
