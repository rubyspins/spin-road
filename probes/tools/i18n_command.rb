# CRuby-only probe for `road i18n` (Road::I18nCommand): compilation, --check current/stale/missing,
# change reporting, UTF-8 determinism, and malformed input refusals.
require "stringio"
require "tmpdir"
require_relative "../../lib/road/i18n_command"

def run_cmd(argv)
  out = StringIO.new
  err = StringIO.new
  code = Road::I18nCommand.run(argv, "road i18n", out, err)
  [code, out.string, err.string]
end

Dir.mktmpdir do |dir|
  loc_dir = File.join(dir, "locales")
  out_file = File.join(dir, "locales.rb")
  Dir.mkdir(loc_dir)

  File.write(File.join(loc_dir, "en.json"), '{"greeting":"Hello, %{name}!","cart":{"items":{"one":"%{count} item","other":"%{count} items"}}}')
  File.write(File.join(loc_dir, "ja.json"), '{"greeting":"こんにちは、%{name}さん！","cart":{"items":{"other":"%{count}点"}}}')
  File.write(File.join(loc_dir, "uk.json"),
    '{"greeting":"Привіт, %{name}!","cart":{"items":{"one":"%{count} товар","few":"%{count} товари","many":"%{count} товарів","other":"%{count} товару"}}}')

  c, _, e = run_cmd(["--check", loc_dir, out_file])
  puts "missing check: code=#{c} err=#{e.include?("does not exist")}"

  c, o, = run_cmd([loc_dir, out_file])
  puts "generate: code=#{c} out=#{o.include?("->")} has_uk=#{File.read(out_file, encoding: "UTF-8").include?("товарів")}"

  c, o, = run_cmd(["--check", loc_dir, out_file])
  puts "current check: code=#{c} out=#{o.include?("is current")}"

  File.write(File.join(loc_dir, "en.json"), '{"greeting":"Hi, %{name}!","cart":{"items":{"one":"%{count} item","other":"%{count} items"}}}')
  c, _, e = run_cmd(["--check", loc_dir, out_file])
  puts "stale check: code=#{c} names_en=#{e.include?("changed: en.json")}"

  # Validation refusals
  bad_dir = File.join(dir, "bad")
  Dir.mkdir(bad_dir)
  File.write(File.join(bad_dir, "en.json"), '{"cart":{"items":{"one":"1 item"}}}')
  c, _, e = run_cmd([bad_dir, File.join(dir, "bad.rb")])
  puts "missing other plural: code=#{c} err=#{e.include?('must include "other"')}"

  File.write(File.join(bad_dir, "en.json"), "{broken json")
  c, _, e = run_cmd([bad_dir, File.join(dir, "bad.rb")])
  puts "invalid json: code=#{c} err=#{e.include?("invalid JSON")}"

  File.delete(File.join(bad_dir, "en.json"))
  File.write(File.join(bad_dir, "BAD_LOCALE.json"), '{"a":"b"}')
  c, _, e = run_cmd([bad_dir, File.join(dir, "bad.rb")])
  puts "bad locale name: code=#{c} err=#{e.include?("invalid locale name")}"
end
