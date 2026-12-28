# frozen_string_literal: true

# Writes a set of files all at once or not at all, for the developer generators (CRuby
# only, never required by an app). New files are created exclusively, so nothing that
# exists is overwritten; a replaced file must still hold the text it was planned from, so
# an edit made meanwhile is kept. Any error, or an interrupt, undoes what was written.
require "fileutils"

class Road
  class FileBatch
    # A replaced file changed after it was read.
    class Changed < StandardError; end

    def initialize
      @dirs = []
      @creates = []
      @replaces = []
    end

    def mkdir(dir) = @dirs << dir
    def create(path, text, mode = nil) = @creates << [path, text, mode]
    def replace(path, before, after) = @replaces << [path, before, after]

    # Directories first, then new files, then the replaced files, each in one rename.
    # Raises the first error after undoing every step taken.
    def commit
      made_dirs = []
      created = []
      staged = []
      renamed = []
      begin
        @dirs.each do |dir|
          next if File.directory?(dir)

          Dir.mkdir(dir)
          made_dirs << dir
        end
        @creates.each do |path, text, mode|
          File.open(path, "wx") do |out|
            created << path
            out.write(text)
          end
          File.chmod(mode, path) if mode
        end
        @replaces.each do |path, _before, after|
          temp = "#{path}.road-#{Process.pid}"
          File.open(temp, "wx") do |out|
            staged << temp
            out.write(after)
          end
          File.chmod(File.stat(path).mode & 0o777, temp)
        end
        @replaces.each_with_index do |(path, before, _), i|
          raise Changed, "#{path} changed while generating: retry the command" unless File.read(path, encoding: "UTF-8") == before

          File.rename(staged[i], path)
          renamed << [path, before]
        end
      rescue Exception # rubocop:disable Lint/RescueException -- Interrupt too: undo, then re-raise
        renamed.reverse_each { |path, before| File.write(path, before) }
        created.reverse_each { |path| File.delete(path) if File.exist?(path) }
        made_dirs.reverse_each { |dir| Dir.rmdir(dir) if File.directory?(dir) && Dir.empty?(dir) }
        raise
      ensure
        staged.each { |temp| File.delete(temp) if File.exist?(temp) }
      end
    end
  end
end
