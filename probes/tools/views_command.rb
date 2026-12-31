# road views and road-views, end to end on CRuby (the compiler never goes into a native
# app). Both spellings run as executables in a scratch app whose path has a space; their
# outputs must be the same bytes. Temporary paths print as <tmp>.
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"
require "digest"

ROOT = File.expand_path("../..", __dir__)

def run(dir, *args, env: {})
  out, err, status = Open3.capture3({ "LC_ALL" => "C", "LANG" => nil }.merge(env), RbConfig.ruby, *args, chdir: dir)
  text = (out + err).gsub($tmp, "<tmp>").lines.map(&:rstrip)
  # The parser's own wording differs across Ruby versions; the template's name does not.
  text = text.map { |line| line.sub(/(is not valid Ruby) \(.*\)\z/, '\1 (...)') }
  [status.exitstatus, text]
end

def road(dir, *args, env: {}) = run(dir, File.join(ROOT, "bin/road"), "views", *args, env:)
def road_views(dir, *args) = run(dir, File.join(ROOT, "bin/road-views"), *args)

def show(label, result)
  status, lines = result
  puts "#{label}: exit #{status}"
  lines.each { |line| puts "  #{line}" }
end

def sha(path) = File.exist?(path) ? Digest::SHA256.file(path).hexdigest[0, 12] : "missing"

Dir.mktmpdir do |base|
  $tmp = File.realpath(base)
  app = File.join($tmp, "my app")
  FileUtils.mkdir_p(File.join(app, "views/posts"))
  File.write(File.join(app, "views/layout.erb"), "<%# locals: (title:) %>\n<title><%= title %></title>\n<main><%= yield %></main>\n")
  File.write(File.join(app, "views/posts/_row.erb"), "<%# locals: (post:) %>\n<li>将棋 <%= post %></li>\n")

  show "road views (no arguments)", road(app)
  first = File.binread(File.join(app, "views.rb"))
  show "road-views (no arguments)", road_views(app)
  puts "same bytes: #{first == File.binread(File.join(app, "views.rb"))}"
  puts "UTF-8 kept: #{first.force_encoding("UTF-8").include?("将棋")}"
  # Escaped, because Ruby reads -e in the caller's locale.
  puts "loads: #{system(RbConfig.ruby, "-e", "require './views'; class Road; def self.h(s) = s.to_s; end; " \
                                         "exit(Views.layout(title: 'T') { Views.posts_row(post: 'p') }.include?(%(<li>\\u5C06\\u68CB p</li>)))",
    chdir: app)}"

  FileUtils.mkdir_p(File.join(app, "out dir"))
  show "custom module and output", road(app, "--module=AppViews", "views", "out dir/app views.rb")
  custom = File.join(app, "out dir/app views.rb")
  road_views(app, "--module", "AppViews", "views", "out dir/other.rb")
  puts "custom same bytes: #{File.binread(custom) == File.binread(File.join(app, "out dir/other.rb"))}"
  puts "custom module: #{File.read(custom)[/^module \w+/]}"

  show "check current", road(app, "--check")
  File.write(File.join(app, "views/layout.erb"), "<%# locals: (title:) %>\n<title><%= title %>!</title>\n<main><%= yield %></main>\n")
  File.write(File.join(app, "views/footer.erb"), "<footer></footer>\n")
  before = sha(File.join(app, "views.rb"))
  show "check stale", road(app, "--check")
  show "road-views check stale", road_views(app, "--check")
  puts "check wrote nothing: #{sha(File.join(app, "views.rb")) == before}"
  show "check stale with a module", road(app, "--check", "--module", "AppViews", "views", "out dir/app views.rb")
  File.delete(File.join(app, "views/footer.erb"))
  show "regenerate", road(app)
  show "check again", road(app, "--check")
  FileUtils.mv(File.join(app, "views/posts/_row.erb"), File.join(app, "views/posts/_item.erb"))
  show "renamed template", road(app, "--check")
  show "check a missing file", road(app, "--check", "views", "none.rb")

  File.write(File.join(app, "views/broken.erb"), "<% if title %>\n<p>open</p>\n")
  before = sha(File.join(app, "views.rb"))
  show "invalid template", road(app)
  puts "invalid template wrote nothing: #{sha(File.join(app, "views.rb")) == before}"
  File.delete(File.join(app, "views/broken.erb"))

  File.write(File.join(app, "views/comment.erb"), "<%# locals: (name:) %>\n<p><%= name # why %></p>\n")
  show "a Ruby comment in an output tag", road(app)
  File.delete(File.join(app, "views/comment.erb"))

  # Haml and Slim go through the spin-weave gem; a stand-in for it keeps this probe to Road's side.
  FileUtils.mkdir_p(File.join($tmp, "weave"))
  File.write(File.join($tmp, "weave/spin_weave.rb"), <<~RUBY)
    module SpinWeave
      class Error < StandardError; end

      def self.to_erb(source, path)
        raise Error, "\#{path}:1: bad indentation" if source.include?("bad")

        source.sub(/^= (.*)/, '<p><%= \\1 %></p>')
      end
    end
  RUBY
  weave = { "RUBYLIB" => [File.join($tmp, "weave"), ENV["RUBYLIB"]].compact.join(":") }
  File.write(File.join(app, "views/posts/note.slim"), "= 1 + 1\n")
  show "Slim without spin-weave", road(app)
  show "Slim with spin-weave", road(app, env: weave)
  puts "the Slim view: #{File.read(File.join(app, "views.rb"), encoding: "UTF-8")[/def self.posts_note.*?end/m].inspect}"
  show "Slim is current", road(app, "--check", env: weave)
  File.write(File.join(app, "views/posts/note.slim"), "= 3\n")
  show "Slim is stale", road(app, "--check", env: weave)
  File.write(File.join(app, "views/posts/note.slim"), "bad\n")
  show "Slim that does not convert", road(app, env: weave)
  File.delete(File.join(app, "views/posts/note.slim"))
  File.write(File.join(app, "views/layout.haml"), "%main= yield\n")
  show "layout.erb and layout.haml", road(app, env: weave)
  File.delete(File.join(app, "views/layout.haml"))

  File.binwrite(File.join(app, "views.rb"), "\xff".b)
  show "corrupt output", road(app, "--check")
  raise "check changed output" unless File.binread(File.join(app, "views.rb")) == "\xff".b

  empty = File.join($tmp, "empty")
  FileUtils.mkdir_p(File.join(empty, "views"))
  show "no templates", road(empty)
  show "no views directory", road($tmp)
  show "a missing directory", road(app, "nowhere")
  show "no directory for the output", road(app, "views", "missing/views.rb")
  show "bad module name", road(app, "--module", "views")
  show "--module without a name", road_views(app, "--module")
  show "unknown option", road(app, "--force")
  show "three paths", road(app, "views", "a.rb", "b.rb")
  show "help", road(app, "--help")
  show "road-views -h", road_views(app, "-h")
  show "road help views", run(app, File.join(ROOT, "bin/road"), "help", "views")
end
