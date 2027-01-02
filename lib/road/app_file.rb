# The app.rb of an app made by road new, as the generators read and edit it: they add
# requires, class lines and mounts, and leave the rest as the app's author wrote it.
# CRuby only, never required by an app.
class Road
  class AppFile
    MISSING_CLASS = "app.rb must define `class <Name> < Road` (as road new writes it)"

    attr_reader :app_module, :app_class, :db_env

    # [AppFile, nil], or [nil, what is wrong].
    def self.read(text)
      return [nil, "app.rb must be UTF-8: fix its encoding"] unless text.valid_encoding?

      app_module = text[/^module ([A-Z][A-Za-z0-9_]*)\b/, 1]
      unless app_module && text.match?(/^\s*def self\.db\b/)
        return [nil, "app.rb must define an app module with `def self.db` (as road new writes it)"]
      end

      app_class = text[/^class ([A-Z][A-Za-z0-9_]*) < Road\b/, 1]
      return [nil, MISSING_CLASS] unless app_class

      [new(text, app_module, app_class), nil]
    end

    def initialize(text, app_module, app_class)
      @lines = text.lines
      @app_module = app_module
      @app_class = app_class
      @db_env = text[/ENV\.fetch\(\s*["']([A-Z][A-Z0-9_]+)["']/, 1] || "#{app_module.upcase}_DB"
    end

    def text = @lines.join
    def names = { app_module:, app_class:, db_env: }

    # Is anything at path or below it: a mount, a prefix or a route of the app's own?
    def routes?(path)
      text.match?(%r{^\s*(?:mount|on|get|post|put|patch|delete)[\s(]+["']#{Regexp.escape(path)}["'/]}) ||
        text.match?(/^\s*resources[\s(]+:#{Regexp.escape(path.delete_prefix("/"))}\b/)
    end

    def requires?(path) = text.include?(%(require_relative "#{path}"))
    def sessions? = class_body.any? { |line| line.match?(/^\s*(?:sessions|server_sessions)\b/) }

    def remove(lines) = @lines = text.sub("#{lines}\n", "").lines

    # Requires after those at the top, skipping the ones that are there.
    def add_top_requires(requires)
      missing = requires.reject { |req| @lines.any? { |line| line.strip == req } }
      return if missing.empty?

      first_def = @lines.index { |line| line.match?(/^(?:module|class)\s+/) } || class_index
      last = (0...first_def).to_a.reverse.find { |i| @lines[i].match?(/^require(?:_relative)?\s+/) }
      @lines.insert(last ? last + 1 : 0, *missing.map { |req| "#{req}\n" })
    end

    # Requires of files that need the app module, right above the class: with those of an
    # earlier resource, or in a block of their own.
    def add_class_requires(paths)
      requires = paths.map { |path| %(require_relative "#{path}"\n) }
      above = last_filled(class_index - 1, 0)
      if above >= 0 && @lines[above].start_with?(%(require_relative "routes/), %(require_relative "controllers/))
        @lines.insert(above + 1, *requires)
      else
        @lines.insert(class_index, *requires, "\n")
      end
    end

    def add_class_lines(lines) = @lines.insert(class_index + 1, *lines, "\n")

    # After the mounts at the end of the class, else before its not_found or its end.
    def add_mount(path, routes_class) = add_route(%(  mount "#{path}", #{routes_class}\n))

    # A mount or a resources line.
    def add_route(mount)
      not_found = ((class_index + 1)...class_end).find { |i| @lines[i].match?(/^\s*not_found\b/) }
      anchor = not_found || class_end
      above = last_filled(anchor - 1, class_index + 1)
      if @lines[above].match?(/^\s*(?:mount|resources|post ".*to:)\s*/)
        @lines.insert(above + 1, mount)
      else
        @lines.insert(anchor, *spaced(mount, above:, anchor:, last: not_found.nil?))
      end
    end

    private

    def class_index = @lines.index { |line| line.match?(/^class #{Regexp.escape(@app_class)} < Road\b/) }
    def class_end = ((class_index + 1)...@lines.length).find { |i| @lines[i].match?(/^end\b/) } || (@lines.length - 1)
    def class_body = @lines[class_index..class_end]

    # mount with a blank line on each side that needs one.
    def spaced(mount, above:, anchor:, last:)
      before = above > class_index && anchor == above + 1 ? ["\n"] : []
      after = last || @lines[anchor - 1].strip.empty? ? [] : ["\n"]
      [*before, mount, *after]
    end

    # The nearest line with text from index up to lowest, or lowest - 1.
    def last_filled(index, lowest)
      index -= 1 while index >= lowest && @lines[index].strip.empty?
      index
    end
  end
end
