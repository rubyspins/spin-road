# frozen_string_literal: true

# The next migration of an app made by road new: checks db/migrations.rb against
# db/migrations/, picks the next version and says what to write. Shared by
# `road generate migration` and `road generate resource`. CRuby only, never required by
# an app.
class Road
  class MigrationPlan
    MIGRATION = /\A(\d+)_([a-z][a-z0-9_]*)\.rb\z/
    INDEX_LINE = %r{\Arequire_relative "migrations/([^"]+)"\z}

    attr_reader :dir, :index, :name, :version, :base, :path, :line, :index_text, :names

    # [plan, nil], or [nil, message] when the index and the files disagree. text is
    # db/migrations.rb as read (under the caller's lock).
    def self.make(name, text, dir: File.join("db", "migrations"), index: File.join("db", "migrations.rb"))
      return [nil, "#{index} must be UTF-8: fix its encoding"] unless text.valid_encoding?

      lines = text.lines.map(&:strip)
      required = lines.filter_map { |line| line[INDEX_LINE, 1] }
      others = lines.select { |line| !line.empty? && !line.start_with?("#") && !INDEX_LINE.match?(line) }
      unless others.empty?
        return [nil, "#{index} has entries that are not migrations/NNN_name: #{others.join("; ")}. " \
                     "List only require_relative \"migrations/NNN_name\" lines there"]
      end
      make_dir = false
      if File.exist?(dir) && !File.directory?(dir)
        return [nil, "#{dir} is a file, not a directory: move it away, then run this again"]
      elsif !File.exist?(dir)
        unless required.empty?
          return [nil, "#{index} requires #{required.join(", ")}, but #{dir} does not exist: " \
                       "restore those files, or remove their lines from #{index}"]
        end
        make_dir = true # an empty index and no migrations yet: the first one creates the directory
      end

      files = make_dir ? [] : Dir.children(dir).reject { |file| file.start_with?(".") }.sort
      strays = files.reject { |file| MIGRATION.match?(file) && File.file?(File.join(dir, file)) }
      return [nil, "#{dir} holds files that are not NNN_name.rb: #{strays.join(", ")}"] unless strays.empty?

      found = files.map do |file|
        m = MIGRATION.match(file)
        [m[1].to_i, m[2], file.delete_suffix(".rb")]
      end
      found.sort_by!(&:first)
      clashes = found.group_by(&:first).select { |_, group| group.length > 1 }
      return [nil, "version used by more than one migration: #{clashes.values.flatten(1).map(&:last).join(", ")}"] unless clashes.empty?

      same = found.find { |_, migration, _| migration == name }
      return [nil, "a migration named #{name} exists already: #{dir}/#{same[2]}.rb"] if same

      listed = found.map(&:last)
      if required != listed
        problems = []
        problems << "not required: #{(listed - required).join(", ")}" unless (listed - required).empty?
        problems << "required but missing: #{(required - listed).join(", ")}" unless (required - listed).empty?
        problems << "not in version order" if problems.empty?
        return [nil, "#{index} disagrees with #{dir} (#{problems.join("; ")}): make each file in #{dir} " \
                     "one require_relative line, in version order, then run this again"]
      end

      version = (found.map(&:first).max || 0) + 1
      width = [3, *found.map { |_, _, base| base[/\A\d+/].length }].max
      [new(dir, index, name, version, "#{version.to_s.rjust(width, "0")}_#{name}", text, make_dir,
        found.map { |_, migration, _| migration }), nil]
    end

    def initialize(dir, index, name, version, base, text, make_dir, names)
      @dir = dir
      @index = index
      @name = name
      @version = version
      @base = base
      @make_dir = make_dir
      @names = names
      @path = File.join(dir, "#{base}.rb")
      @line = %(require_relative "migrations/#{base}"\n)
      @index_text = text.end_with?("\n") || text.empty? ? text + line : "#{text}\n#{line}"
    end

    def make_dir? = @make_dir

    # The migration file: a header saying how it runs, then body (the lines inside the
    # block), or a commented-out start guessed from the name.
    def source(body = nil)
      body ||= skeleton.map { |line| "# #{line}" }
      <<~RUBY
        # #{name}: write the change below. The app applies it once, the next time its migrate
        # command runs (bundle exec ruby server.rb migrate, or the binary's migrate). Never edit a
        # migration that has run: add another. The operations: spin-off's docs/migrations.md.
        Spinoff.migration(#{version}) do |schema|
        #{body.map { |line| "  #{line}" }.join("\n")}
        end
      RUBY
    end

    # A commented-out start, from the name alone: create_events suggests a table, and
    # add_stock_to_items a column of items.
    def skeleton
      if (m = name.match(/\Acreate_([a-z][a-z0-9_]*)\z/))
        ["schema.create_table(:#{m[1]}) do |t|", "  t.primary_key :id", "  t.string :name, null: false", "end"]
      elsif (pair = column_and_table)
        ["schema.add_column(:#{pair[1]}, :#{pair[0]}, :string)"]
      else
        ["schema.add_column(:table_name, :column_name, :string)"]
      end
    end

    IDENTIFIER = /\A[a-z][a-z0-9_]*\z/

    # add_stock_to_items => ["stock", "items"], split at the last _to_ (no backtracking).
    def column_and_table
      return nil unless name.start_with?("add_")

      cut = name.rindex("_to_")
      return nil if cut.nil? || cut <= 4

      column = name[4...cut]
      table = name[(cut + 4)..]
      column.match?(IDENTIFIER) && table.match?(IDENTIFIER) ? [column, table] : nil
    end
  end
end
