# frozen_string_literal: true

# What the generators that change a whole app share: they plan every file first, then write
# all of them or none (Road::FileBatch). A subclass has USAGE, FLAGS and plan. CRuby only,
# never required by an app.
require_relative "file_batch"
require_relative "resource_command"

class Road
  class AppGenerator
    INDEX = File.join("db", "migrations.rb")

    class Refused < StandardError; end

    def self.run(argv, out = $stdout, err = $stderr)
      if ["-h", "--help"].include?(argv.first)
        out.print help
        return 0
      end
      unknown = (argv - self::FLAGS).first
      if unknown
        err.puts "road: unknown argument #{unknown}", "road: usage: #{self::USAGE}"
        return 2
      end

      generate(argv, out, err)
    end

    def self.generate(argv, out, err)
      new(argv, out).run
      0
    rescue Refused => e
      err.puts "road: #{e.message}"
      1
    rescue FileBatch::Changed, SystemCallError, IOError => e
      err.puts "road: could not write the files (#{e.message}); nothing changed. Check file permissions, then run this again"
      1
    end
    private_class_method :generate

    def initialize(argv, out)
      @dry = argv.include?("--dry-run")
      @out = out
      @creates = []
      @replaces = []
    end

    def run
      [INDEX, "app.rb", "server.rb"].each do |path|
        refuse "no #{path} here: run this in the directory of an app made by road new" unless File.file?(path)
      end
      File.open(INDEX, "r:UTF-8") do |index|
        index.flock(File::LOCK_EX)
        refuse "#{INDEX} changed during generation: retry the command" unless File.identical?(index, INDEX)

        plan(index.read)
        write unless @dry
        report
      end
    end

    private

    def refuse(message) = raise(Refused, message)
    def next_steps = "road db migrate && road test"

    def check_free
      existing = @creates.map(&:first).select { |path| File.exist?(path) }
      refuse "destination already exists: #{existing.join(", ")}. Remove or rename it before running again" unless existing.empty?
    end

    def read(path)
      text = File.read(path, encoding: "UTF-8")
      text.valid_encoding? ? text : refuse("#{path} must be UTF-8: fix its encoding")
    end

    # New views, and views.rb compiled with them. changed holds existing ones with their new text.
    def plan_views(views, changed = {})
      compiled, problem = ResourceCommand.compile_views_with(views.merge(changed))
      refuse problem if problem

      views.sort.each { |rel, text| @creates << [File.join("views", rel), text] }
      changed.each { |rel, text| @replaces << [File.join("views", rel), read(File.join("views", rel)), text] }
      if File.exist?("views.rb")
        @replaces << ["views.rb", read("views.rb"), compiled]
      else
        @creates << ["views.rb", compiled]
      end
    end

    def directories = @creates.flat_map { |path, _| parents(File.dirname(path)) }.uniq.reject { |dir| File.directory?(dir) }
    def parents(dir) = dir == "." ? [] : [*parents(File.dirname(dir)), dir]

    def write
      batch = FileBatch.new
      @new_dirs = directories
      @new_dirs.each { |dir| batch.mkdir(dir) }
      @creates.each { |path, text| batch.create(path, text) }
      @replaces.each { |path, before, after| batch.replace(path, before, after) }
      batch.commit
    end

    def report
      created = [*(@new_dirs || directories).map { |dir| "#{dir}/" }, *@creates.map(&:first)]
      changes = created.map { |path| "create #{path}" } + @replaces.map { |path, *| "update #{path}" }
      return @out.puts(changes.map { |change| "would #{change}" }) if @dry

      @out.puts changes, "next: #{next_steps}"
    end
  end
end
