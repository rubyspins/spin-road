# road agents in the apps people have: made by an older road (agents_command/ has the AGENTS.md of
# two releases), with the owner's own text, with CRLF line ends, without the file, and with markers
# that are broken. What the part says is checked by agent_guide.rb.
require "open3"
require "stringio"
require "tmpdir"
require "fileutils"
require "rbconfig"
require_relative "../../lib/road/agents_command"

ROOT = File.expand_path("../..", __dir__)
PART = Road::AgentsCommand::PART
OLD = "<!-- road:start -->\nWhat an older Road wrote\n<!-- road:end -->".freeze

def released(version) = File.binread(File.join(__dir__, "agents_command", "#{version}.md"))

# The exit status and what it printed.
def road_agents(*argv)
  printed = StringIO.new
  status = Road::AgentsCommand.run(argv, out: printed, err: printed)
  "exit #{status}, #{printed.string}"
end

def bytes = File.exist?("AGENTS.md") ? File.binread("AGENTS.md") : nil

def second_run(expected, changed:)
  again = road_agents
  return if bytes == expected.b && (!changed || again.include?("is up to date"))

  puts "  the second run differs: #{again}"
end

# An app whose AGENTS.md is text. Without expected, nothing may change.
def app(label, text, expected = text)
  Dir.mktmpdir do |dir|
    Dir.chdir(dir) do
      File.write("Gemfile", "")
      File.binwrite("AGENTS.md", text) if text
      puts "#{label}:", "  --check: #{road_agents "--check"}"
      puts "  --check changed the file" unless bytes == text&.b
      puts "  #{road_agents}", "  as expected: #{bytes == expected.b}"
      second_run(expected, changed: text != expected)
      puts "  other files: #{Dir.children(".")}" unless Dir.children(".").sort == %w[AGENTS.md Gemfile]
    end
  end
end

def crlf(text) = text.gsub("\n", "\r\n")

app "from road 0.19", released("0.19.1"), "#{PART}\n"
app "from road 0.20", released("0.20.1"), "#{PART}\n"
app "from road 0.20, with CRLF", crlf(released("0.20.1")), crlf("#{PART}\n")
app "from road 0.19, with a rule of the owner", "#{released("0.19.1")}- Ask before you deploy.\n",
  "#{released("0.19.1")}- Ask before you deploy.\n\n#{PART}\n"
app "without the file", nil, "#{PART}\n"
app "an empty file", "", "#{PART}\n"
app "the owner's text, without a last line end", "# Mine\n\nБез крапки", "# Mine\n\nБез крапки\n\n#{PART}\n"
app "the owner's text above and below", "# Mine  \n\n#{OLD}\n\n\tBelow, no line end", "# Mine  \n\n#{PART}\n\n\tBelow, no line end"
app "the same with CRLF", crlf("# Mine\n#{OLD}\nBelow\n"), crlf("# Mine\n#{PART}\nBelow\n")
app "the owner's LF around a part with CRLF", "# Mine\n#{crlf(OLD)}\r\nBelow\n", "# Mine\n#{crlf(PART)}\r\nBelow\n"
app "a part that is current", "# Mine\n#{PART}\nBelow\n"
app "markers named inside a sentence", "Keep `<!-- road:start -->` as it is.\n", "Keep `<!-- road:start -->` as it is.\n\n#{PART}\n"

app "only a start", "<!-- road:start -->\nText\n"
app "only an end", "Text\n<!-- road:end -->\n"
app "the end first", "<!-- road:end -->\n<!-- road:start -->\n"
app "two parts", "#{OLD}\n#{OLD}\n"
app "not UTF-8", "caf\xE9\n"
app "UTF-16", "Mine\n".encode("UTF-16LE")

Dir.mktmpdir do |dir|
  Dir.chdir(dir) do
    puts "without a Gemfile:"
    puts "  #{road_agents}", "  wrote: #{Dir.children(".")}"
    File.write("Gemfile", "")
    File.write("CLAUDE.md", "Mine\n")
    File.chmod(0o600, "CLAUDE.md")
    File.symlink("CLAUDE.md", "AGENTS.md")
    puts "a link to another file:"
    puts "  #{road_agents}", "  still a link: #{File.symlink?("AGENTS.md")}, the file has both: #{File.read("CLAUDE.md") == "Mine\n\n#{PART}\n"}, " \
         "mode #{(File.stat("CLAUDE.md").mode & 0o777).to_s(8)}"
  end
end

Dir.mktmpdir do |dir|
  puts "as a command:"
  File.write(File.join(dir, "Gemfile"), "")
  [%w[--check], [], %w[--check], %w[--force], %w[--help]].each do |argv|
    out, err, status = Open3.capture3(RbConfig.ruby, File.join(ROOT, "bin/road"), "agents", *argv, chdir: dir)
    puts "  road agents #{argv.join}: exit #{status.exitstatus}", out.gsub(/^/, "    out: "), err.gsub(/^/, "    err: ")
  end
end
