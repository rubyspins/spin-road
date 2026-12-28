# road generate model and road db check CLI contract (CRuby only): help, usage errors,
# argument validation, missing app.rb, and clear guidance when spinoff/model_emitter is
# not present in the bundle. <tmp> is the scratch dir.
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin/road")

def road(dir, label, *args, env: {})
  out, err, status = Open3.capture3({ "INVENTORY_DB" => nil }.merge(env), RbConfig.ruby, ROAD, *args, chdir: dir)
  puts "#{label}: exit #{status.exitstatus}"
  (out + err).gsub($tmp, "<tmp>").each_line do |line|
    puts "  #{line.rstrip}"
  end
end

Dir.mktmpdir do |base|
  $tmp = File.realpath(base)
  app = File.join($tmp, "my app")
  FileUtils.mkdir_p(app)
  File.write(File.join(app, "app.rb"), <<~RUBY)
    module Inventory
      def self.path = ENV.fetch("INVENTORY_DB", "inventory.sqlite3")
    end
  RUBY

  road app, "generate model help", "generate", "model", "--help"
  road app, "db check help", "db", "check", "--help"
  road app, "missing table flag", "generate", "model", "article"
  road app, "bad model name", "generate", "model", "Bad-Name", "--table", "articles"
  road app, "reserved model name", "generate", "model", "model", "--table", "articles"
  road app, "bad table name", "generate", "model", "article", "--table", "Bad-Table"
  road app, "unknown option", "generate", "model", "article", "--table", "articles", "--bogus"
  road $tmp, "no app.rb for model", "generate", "model", "article", "--table", "articles"
  road $tmp, "no app.rb for db check", "db", "check"
  road app, "db check unknown flag", "db", "check", "--bogus"
end
