# road doctor with the optional spin-doctor gem absent, present and broken, on CRuby. The
# gem here is a stand-in: what the real one checks is tested in its own repository. Only what
# is the same on every machine is printed.
require "json"
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"

ROOT = File.expand_path("../..", __dir__)
SECRET = "sk-do-not-print"
PROVIDER = <<~'RUBY'
  module SpinDoctor
    Result = Data.define(:id, :status, :title, :evidence, :remedy) do
      def to_h = super.merge(status: status.to_s)
    end
    Report = Data.define(:results)
    ALL = [["spinel.compiler", :failure, "Spinel", "a second answer", nil], ["project.kind", :pass, "Project", "a Road app", nil],
           ["project.version", :skipped, "Version", "no spin.toml", nil], ["bundle.gems", :warning, "Gems", "not installed: x 1", "Run bundle install"]]

    def self.check(_dir, env:, skip:, runtime:)
      ruby = Result.new("project.ruby", :warning, "Required Ruby", "asked with #{runtime}", "Switch")
      Report.new([*ALL.map { |row| Result.new(*row) }, ruby].reject { |result| skip.include?(result.id) })
    end
  end
RUBY

# activate: the bundle has the gem.
def doctor(dir, *args, lib: nil, activate: !lib.nil?)
  code = "Gem.loaded_specs['spin-doctor'] = Gem::Specification.new('spin-doctor', '1'); " if activate
  code = "#{code}ARGV.unshift('doctor'); load #{File.join(ROOT, "bin/road").inspect}"
  out, err, status = Open3.capture3({ "API_KEY" => SECRET }, RbConfig.ruby, *(["-I", lib] if lib), "-e", code, "--", *args, chdir: dir)
  puts "  a secret was printed" if (out + err).include?(SECRET) || (out + err).include?(dir)
  [out, err, status.exitstatus]
end

# The status that the results call for.
def expected(document) = document["results"].any? { |result| result["status"] == "failure" } ? 1 : 0

def show(label, dir, **options)
  text, err, status = doctor(dir, **options)
  json, _, json_status = doctor(dir, "--json", **options)
  document = JSON.parse(json)
  puts "#{label}:"
  show_document(document)
  puts "  text and JSON agree: #{text.lines.size == document["results"].size + 1 && status == json_status}"
  puts "  exit status: #{status == 2 ? 2 : "as the results say, #{status == expected(document)}"}"
  puts "  same JSON again: #{json == doctor(dir, "--json", **options).first}", "  standard error: #{err.inspect}"
  puts text.lines.grep(/Project|Gems|Required|spin-doctor/).map { |line| "  #{line}" }
end

def show_document(document)
  results = document["results"]
  ids = results.map { |result| result["id"] }
  puts "  schema #{document["schema"]}, ok as the results say: #{document["ok"] == expected(document).zero?}"
  puts "  keys: #{results.flat_map(&:keys).uniq.join(" ")}", "  ids: #{ids.join(" ")}", "  each id once: #{ids.uniq == ids}"
end

Dir.mktmpdir do |base|
  base = File.realpath(base)
  app = File.join(base, "my app")
  good = File.join(base, "good")
  broken = File.join(base, "broken")
  [app, good, broken].each { |dir| FileUtils.mkdir_p(dir) }
  # Files that would leave a mark if doctor ran them.
  %w[Gemfile config.ru server.rb].each { |file| File.write(File.join(app, file), "File.write(\"marker\", \"\")\n") }
  File.write(File.join(good, "spin_doctor.rb"), PROVIDER)
  File.write(File.join(broken, "spin_doctor.rb"), "raise \"#{SECRET}\"\n")

  show "without spin-doctor", app
  show "installed, but not in the bundle", app, lib: good, activate: false
  show "with spin-doctor", app, lib: good
  show "with a broken spin-doctor", app, lib: broken
  guide = File.join(app, "AGENTS.md")
  old = File.read(File.join(__dir__, "agents_command/0.20.1.md"))
  { "of an older road" => old, "with an old part" => "Mine\n<!-- road:start -->\nOld\n<!-- road:end -->\n", "without Road's part" => "Mine\n",
    "with a broken part" => "<!-- road:start -->\n", "of this road" => File.read(File.join(ROOT, "examples/starter/AGENTS.md")) }.each do |name, text|
    File.write(guide, text)
    results = JSON.parse(doctor(app, "--json").first)["results"]
    puts "an AGENTS.md #{name}: #{results.find { |result| result["id"] == "app.agents" }&.values&.join(", ") || "nothing to say"}"
  end
  File.delete(guide)
  puts "ran nothing of the app: #{Dir.children(app).sort == %w[Gemfile config.ru server.rb]}"
  spin_up = File.join(ROOT, "lib/road/spin_up_command.rb")
  { "good" => good, "broken" => broken }.each do |name, lib|
    code = "Gem.loaded_specs['spin-doctor'] = Gem::Specification.new('spin-doctor', '1'); require #{spin_up.inspect}; " \
           "print Road::SpinUpCommand.provided_checks_pass?(Dir.pwd, ENV, false, $stderr)"
    out, err, = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", code, chdir: app)
    puts "road spin-up with a #{name} spin-doctor goes on: #{out}", err.lines.map { |line| "  #{line}" }
  end
  %w[--yaml extra].each { |arg| puts "road doctor #{arg}: exit #{doctor(app, arg).last}, #{doctor(app, arg)[1]}" }
end
