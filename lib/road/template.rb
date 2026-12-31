# Road::Template turns ERB files into plain Ruby view methods at build time. Spinel
# refuses `binding`, so Tilt and ERB#result cannot render at run time; the generated
# file is ordinary Ruby that both runtimes compile. bin/road-views drives it. This file
# runs on CRuby only and is never required by an app.
#
#   views/layout.erb   <%# locals: (title:) %>
#                      <title><%= title %></title><main><%= yield %></main>
#   views/index.erb    <%# locals: (posts:, notice: nil) %>
#                      <% posts.each do |post| %><h2><%= post.title %></h2><% end %>
#
#   bin/road-views views          # writes views.rb, module Views
#
#   html Views.layout(title: "Board") { Views.index(posts: posts) }
#
# Tags: <%= expr %> HTML-escapes through Road.h, <%== expr %> inserts as is (for
# partials: <%== Views.row(post: post) %>), <% code %> runs Ruby, <%# ... %> is a
# comment, <%% writes a literal "<%". <%= yield %> inserts the block's HTML unescaped.
# A line holding only a <% %> or <%# %> tag leaves no blank line behind, and -%>
# drops the newline after any tag. The file's final newline is dropped, so a partial
# inserted on its own line adds no blank line. The first comment may declare the method's keyword
# parameters, as Rails strict locals do: <%# locals: (posts:, notice: nil) %>.
#
# views/posts/_row.erb becomes Views.posts_row: directories join with "_" and a
# leading "_" is dropped. Other methods of the module (helpers) can live in a file
# that reopens it.
require "prism"

class Road
  module Template
    TAG = /<%(%|==|=|#)?(.*?)(-?)%>/m # the grammar next_tag scans without backtracking
    KINDS = ["%", "==", "=", "#"].freeze

    # One tag found by next_tag: where it starts and ends, and TAG's three groups.
    Tag = Struct.new(:first, :last, :kind, :inner, :trim)

    # The first match of TAG in text at or after pos, or nil, found with index scans
    # (TAG itself backtracks quadratically over many unclosed "<%").
    def self.next_tag(text, pos)
      start = text.index("<%", pos)
      return nil if start.nil?

      from = start + 2
      kind = nil
      close = nil
      KINDS.each do |k|
        next unless text[from, k.length] == k

        close = text.index("%>", from + k.length)
        next unless close

        kind = k
        from += k.length
        break
      end
      close ||= text.index("%>", from)
      return nil if close.nil?

      trim = close > from && text[close - 1] == "-" ? "-" : ""
      Tag.new(start, close + 2, kind, text[from...(close - trim.length)], trim)
    end

    # True when literal's last line holds only spaces and tabs (a tag alone on its line).
    def self.blank_tail?(literal)
      line = literal[((literal.rindex("\n") || -1) + 1)..]
      line.match?(/\A[ \t]*\z/)
    end
    LOCALS = /\A\s*locals:\s*\((.*)\)\s*\z/m

    # The Ruby source of one view method named name, from ERB source.
    def self.method_source(name, erb, path = name)
      params = nil
      body = []
      text = erb.delete_suffix("\n")
      pos = 0
      while (m = next_tag(text, pos))
        literal = text[pos...m.first]
        kind = m.kind
        inner = m.inner
        trim = m.trim
        after = m.last
        if kind == "%"
          body << literal_line(literal + "<%")
          pos = m.first + 3
          next
        end
        line_only = (kind.nil? || kind == "#") && blank_tail?(literal) &&
                    text[after..].match?(/\A[ \t]*(\n|\z)/)
        if line_only
          literal = literal[0, (literal.rindex("\n") || -1) + 1] # drop the tag line's indentation
          after = text.index("\n", after)&.+(1) || text.length
        elsif trim == "-" && text[after] == "\n"
          after += 1
        end
        body << literal_line(literal) unless literal.empty?
        case kind
        when "#"
          if (decl = inner.match(LOCALS))
            raise ArgumentError, "#{path}: locals declared twice" if params

            params = decl[1].strip
          end
        when "=="
          body << "  __out << (#{inner.strip}).to_s"
        when "="
          expr = inner.strip
          body << (expr == "yield" ? "  __out << yield.to_s" : "  __out << Road.h(#{argument(expr)})")
        else
          body << "  #{inner.strip}"
        end
        pos = after
      end
      rest = text[pos..]
      body << literal_line(rest) unless rest.empty?
      signature = params.nil? || params.empty? ? "" : "(#{params})"
      ["def self.#{name}#{signature}", "  __out = +\"\"", *body, "  __out", "end"].join("\n")
    end

    # The names of the Ruby keywords in code, which need not be complete: an <% if x %> is not.
    def self.keywords(code) = Prism.lex(code).value.filter_map { |token, _| token.type[/\AKEYWORD_(.+)/, 1] }

    # expr as a method argument: `"new" if admin` is one only inside its own parentheses.
    def self.argument(expr) = keywords(expr).any? { |word| word.end_with?("_MODIFIER") } ? "(#{expr})" : expr

    def self.literal_line(str) = "  __out << #{literal(str)}"

    NAMED = { "\n" => "\\n", "\t" => "\\t", "\r" => "\\r", "\f" => "\\f", "\v" => "\\v", "\b" => "\\b",
             "\a" => "\\a", "\e" => "\\e", "\"" => "\\\"", "\\" => "\\\\" }.freeze

    # A double-quoted Ruby literal for str, the same under every locale: what
    # String#inspect writes under UTF-8. inspect itself escapes every non-ASCII character
    # when the process's default encoding is US-ASCII (LANG unset), which made the
    # generated file depend on who ran road-views.
    def self.literal(str)
      chars = str.dup.force_encoding(Encoding::UTF_8).chars
      out = +'"'
      chars.each_with_index do |c, i|
        out << if !c.valid_encoding? then c.bytes.map { |b| format("\\x%02X", b) }.join
               elsif NAMED.key?(c) then NAMED[c]
               elsif c == "#" && %w[{ $ @].include?(chars[i + 1]) then "\\#"
               elsif c.ord < 0x20 || c.ord == 0x7f then format("\\u%04X", c.ord)
               else c
               end
      end
      out << '"'
    end

    # Views.<name> for a template path relative to the views directory.
    def self.method_name(relative)
      parts = relative.delete_suffix(".erb").split("/")
      parts[-1] = parts[-1].delete_prefix("_")
      name = parts.join("_")
      raise ArgumentError, "#{relative}: #{name.inspect} is not a method name" unless name.match?(/\A[a-z_][a-z0-9_]*\z/)

      name
    end

    # Raises ArgumentError naming the template when its Ruby does not parse (an <% if %>
    # without <% end %>, a typo inside <%= %>), instead of writing a file that cannot load.
    def self.check_syntax(method, relative)
      RubyVM::InstructionSequence.compile(method)
    rescue SyntaxError => e
      # Prism marks each problem "| ^~~ message"; older parsers print "file:line: message".
      detail = e.message[/\^~*\s+(\S.*)$/, 1] || e.message.lines.first.to_s.strip.sub(/\A.*?:\d+: /, "")
      raise ArgumentError, "#{relative}: the template is not valid Ruby (#{detail})"
    end

    # The whole generated file for every .erb under dir.
    def self.compile_dir(dir, module_name = "Views")
      files = Dir.glob("**/*.erb", base: dir).sort
      raise ArgumentError, "no .erb files in #{dir}" if files.empty?

      sources = {}
      files.each { |relative| sources[relative] = File.read(File.join(dir, relative), encoding: "UTF-8") }
      compile_sources(sources, File.basename(dir), module_name)
    end

    # The whole generated file for a relative-path => ERB-source Hash.
    def self.compile_sources(sources, dir_name = "views", module_name = "Views")
      raise ArgumentError, "no .erb files in #{dir_name}" if sources.empty?

      seen = {}
      methods = sources.keys.sort.map do |relative|
        name = method_name(relative)
        raise ArgumentError, "#{relative} and #{seen[name]} both make #{module_name}.#{name}" if seen[name]

        seen[name] = relative
        method = method_source(name, sources[relative], relative)
        check_syntax(method, relative)
        ("# #{relative}\n" + method).gsub(/^(?=.)/, "  ")
      end
      <<~RUBY
        # Generated by bin/road-views from #{dir_name}/*.erb. Do not edit: change the
        # templates and run bin/road-views again. Each template is one method of #{module_name}.
        module #{module_name}
        #{methods.join("\n\n")}
        end
      RUBY
    end
  end
end
