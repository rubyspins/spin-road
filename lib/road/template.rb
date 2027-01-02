# Road::Template turns ERB files, and with the spin-weave gem Haml and Slim files, into
# plain Ruby view methods at build time. Spinel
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
# <%== Views.card(title: t) do %>...<% end %> passes the HTML between the tags to card,
# whose <%= yield %> inserts it. Use <%== here: <%= escapes the HTML that card returns.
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
    # What a views directory may hold, side by side. spin-weave writes Haml and Slim as ERB.
    EXTENSIONS = %w[.erb .haml .slim].freeze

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
      method = MethodSource.new(name, erb.delete_suffix("\n"), path).to_s
      instance_variables?(method) ? method.sub("def self.", "def ") : method
    end

    # A template that reads @book is a method of the controller that sets it.
    def self.instance_variables?(method) = Prism.lex(method).value.any? { |token, _| token.type == :INSTANCE_VARIABLE }

    # Writes one view method, a tag at a time.
    class MethodSource
      # An output tag's block that is still open: its own buffer, what closes the statement
      # after "end", and how many Ruby blocks were open before it.
      OutputBlock = Struct.new(:buffer, :closing, :depth)

      def initialize(name, text, path)
        @name = name
        @text = text
        @path = path
        @params = nil
        @body = []
        @depth = 0
        @blocks = []
        @buffers = 0
      end

      def to_s
        pos = 0
        while (tag = Template.next_tag(@text, pos))
          pos = tag.kind == "%" ? escaped_tag(tag, pos) : tag(tag, pos)
        end
        literal(@text[pos..])
        signature = @params.nil? || @params.empty? ? "" : "(#{@params})"
        ["def self.#{@name}#{signature}", "  __out = +\"\"", *@body, "  __out", "end"].join("\n")
      end

      private

      # The buffer the text goes to: the innermost open block's.
      def out = @blocks.empty? ? "__out" : @blocks.last.buffer

      # <%% writes "<%". Returns where the text goes on, as tag does.
      def escaped_tag(tag, pos)
        literal("#{@text[pos...tag.first]}<%")
        tag.first + 3
      end

      def tag(tag, pos)
        before, after = trimmed(tag, @text[pos...tag.first])
        literal(before)
        case tag.kind
        when "#" then locals(tag.inner)
        when "==", "=" then output(tag.kind, tag.inner.strip)
        else code(tag.inner.strip)
        end
        after
      end

      # The text before the tag and where the text after it starts, without the line of a tag that
      # stands alone on it.
      def trimmed(tag, before)
        after = tag.last
        if (tag.kind.nil? || tag.kind == "#") && Template.blank_tail?(before) && @text[after..].match?(/\A[ \t]*(\n|\z)/)
          return [before[0, (before.rindex("\n") || -1) + 1], @text.index("\n", after)&.+(1) || @text.length]
        end

        [before, tag.trim == "-" && @text[after] == "\n" ? after + 1 : after]
      end

      def literal(str)
        @body << Template.literal_line(str, out) unless str.empty?
      end

      def locals(comment)
        return unless (declared = comment.match(LOCALS))
        raise ArgumentError, "#{@path}: locals declared twice" if @params

        @params = declared[1].strip
      end

      def output(kind, code)
        opens = Template.nesting(code)
        opening, closing = Template.output_call(kind, code, opens.positive?)
        return open_block("#{opening}#{code}", closing, opens) if opens.positive?

        closing = "\n  #{closing}" if Template.comment?(code) # which would comment it out
        @body << "  #{out} << #{opening}#{code}#{closing}"
      end

      def open_block(statement, closing, opens)
        @body << "  #{out} << #{statement}"
        @blocks << OutputBlock.new("__out#{@buffers += 1}", closing, @depth)
        @depth += opens
        @body << "  #{out} = +\"\""
      end

      def code(code)
        @depth += Template.nesting(code)
        return close_block(code) if @blocks.any? && @depth <= @blocks.last.depth && code.match?(/\Aend\b/)

        @body << "  #{code}"
      end

      def close_block(code)
        block = @blocks.pop
        @body << "  #{block.buffer}" << "  #{code}#{block.closing}"
      end
    end

    # DO_BLOCK is the do of a call without parentheses, DO_LAMBDA a lambda's. DO_LOOP belongs to
    # a while, until or for, which counts already.
    OPENERS = %w[IF UNLESS CASE WHILE UNTIL FOR BEGIN DO DO_BLOCK DO_LAMBDA DEF CLASS MODULE].freeze

    # How many blocks code opens and leaves open: 1 for `list.each do |x|`, -1 for `end`.
    def self.nesting(code)
      words = keywords(code)
      words.count { |word| OPENERS.include?(word) } - words.count("END")
    end

    # The names of the Ruby keywords in code, which need not be complete: an <% if x %> is not.
    def self.keywords(code) = Prism.lex(code).value.filter_map { |token, _| token.type[/\AKEYWORD_(.+)/, 1] }

    # True for `<%= name # why %>`.
    def self.comment?(code) = Prism.lex(code).value.any? { |token, _| token.type == :COMMENT }

    # What goes before and after an output tag's code. A modifier (`"new" if admin`) and a call
    # with a do block are arguments only inside their own parentheses.
    def self.output_call(kind, code, block)
      return ["(", ").to_s"] if kind == "=="
      return ["", ".to_s"] if code == "yield"

      block || keywords(code).any? { |word| word.end_with?("_MODIFIER") } ? ["Road.h((", "))"] : ["Road.h(", ")"]
    end

    def self.literal_line(str, out = "__out") = "  #{out} << #{literal(str)}"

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
      parts = relative.delete_suffix(File.extname(relative)).split("/")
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

    # The templates under dir: relative path => source.
    def self.sources(dir)
      Dir.glob("**/*{#{EXTENSIONS.join(",")}}", base: dir).sort.to_h do |relative|
        [relative, File.read(File.join(dir, relative), encoding: "UTF-8")]
      end
    end

    # Whether there is a template at path, given without its extension.
    def self.exist?(path) = EXTENSIONS.any? { |ext| File.exist?("#{path}#{ext}") }

    # The patterns of the templates in paths: "views/*.erb", or "views/*.{erb,slim}".
    def self.pattern(dir, paths)
      found = EXTENSIONS.select { |ext| paths.any? { |path| path.end_with?(ext) } }.map { |ext| ext.delete_prefix(".") }
      "#{dir}/*.#{found.one? ? found.first : "{#{found.join(",")}}"}"
    end

    # A template's source as ERB. Only a Haml or Slim file loads spin-weave, on CRuby at build time.
    def self.erb(source, relative)
      return source if relative.end_with?(".erb")

      begin
        require "spin_weave"
      rescue LoadError => e
        raise ArgumentError, "#{relative} needs the spin-weave gem: add gem \"spin-weave\" to the Gemfile (#{e.message})"
      end
      begin
        SpinWeave.to_erb(source, relative)
      rescue SpinWeave::Error => e
        raise ArgumentError, e.message
      end
    end

    # The whole generated file for every template under dir.
    def self.compile_dir(dir, module_name = "Views") = compile_sources(sources(dir), File.basename(dir), module_name, dir)

    # The whole generated file for a relative-path => template-source Hash.
    def self.compile_sources(sources, dir_name = "views", module_name = "Views", dir = dir_name)
      raise ArgumentError, "no .erb, .haml or .slim files in #{dir}" if sources.empty?

      seen = {}
      methods = sources.keys.sort.map do |relative|
        name = method_name(relative)
        raise ArgumentError, "#{relative} and #{seen[name]} both make #{module_name}.#{name}" if seen[name]

        seen[name] = relative
        method = method_source(name, erb(sources[relative], relative), relative)
        check_syntax(method, relative)
        [relative, method]
      end
      shared, actions = methods.partition { |_relative, method| method.start_with?("def self.") }
      blocks = shared.map { |relative, method| indent("# #{relative}\n#{method}") }
      blocks << indent(ActionViews.new(shared, actions, module_name).to_s) if actions.any?
      <<~RUBY
        # Generated by bin/road-views from #{pattern(dir_name, sources.keys)}. Do not edit: change the
        # templates and run bin/road-views again. Each template is one method of #{module_name}.
        module #{module_name}
        #{blocks.join("\n\n")}
        end
      RUBY
    end

    def self.indent(code) = code.gsub(/^(?=.)/, "  ")

    # The module Views::Actions, which a controller includes: the templates that read its instance
    # variables, and view_html, which finds the one for "books/show" and puts the layout around it.
    class ActionViews
      LAYOUT = "layouts/application"

      # Both are lists of a template's path and its method.
      def initialize(shared, actions, module_name)
        @shared = shared
        @actions = actions
        @module_name = module_name
      end

      def to_s
        methods = @actions.map { |relative, method| "# #{relative}\n#{method}" }
        parts = ["private", lookup, *methods]
        "# For controllers: include #{@module_name}::Actions\nmodule Actions\n#{Template.indent(parts.join("\n\n"))}\nend"
      end

      private

      def calls
        @calls ||= (@shared.map { |relative, method| [relative, method, "#{@module_name}."] } +
                    @actions.map { |relative, method| [relative, method, ""] }).sort_by(&:first)
      end

      def layout = calls.find { |relative, method, _receiver| path(relative) == LAYOUT && !locals?(method) }
      def locals?(method) = method.lines.first.include?("(")
      def path(relative) = relative.delete_suffix(File.extname(relative))

      # A partial, a layout and a template that declares locals are not an action's own.
      def page?(relative, method) = !File.basename(relative).start_with?("_") && !relative.start_with?("layouts/") && !locals?(method)

      def lookup
        pages = calls.select { |relative, method, _receiver| page?(relative, method) }
        whens = pages.map do |relative, _method, receiver|
          "         when #{path(relative).inspect} then #{receiver}#{Template.method_name(relative)}"
        end
        wrap = "return html if html.nil? || !layout\n\n  #{layout[2]}#{Template.method_name(layout[0])} { html }" if layout
        <<~RUBY.chomp
          def view_html(name, layout)
            html = case name
          #{whens.join("\n")}
                   end
            #{wrap || "html"}
          end
        RUBY
      end
    end
  end
end
