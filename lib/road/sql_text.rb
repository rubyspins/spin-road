# Finds SQL text with a computed value in it, for road verify: where("name = '#{name}'") lets
# whoever wrote the name write SQL. It reads the app with Prism and runs nothing. Constants and
# what is made from them are fine; whatever it can't follow is not. It looks inside one method at
# a time, so text that another method makes is not found. CRuby only, never required by an app.
class Road
  module SqlText
    Finding = Struct.new(:file, :line, :call, :value, :call_line)

    # Spinoff sends the first argument of these as it stands.
    SENDS = %i[lit fetch_all fetch_values single_value each_row each_values where having].freeze
    # Other objects have these too, so only for a text that starts as SQL does.
    RUNS = %i[run write].freeze
    SQL = /\A\s*(?:select|insert|update|delete|with|create|alter|drop|pragma|replace|vacuum|analyze)\b/i
    # Nobody's input reaches these, or they are not the app's own code.
    LEFT_OUT = %r{\A(?:build|vendor|node_modules|test|spec|tmp|db/migrations)/}
    ALLOW = /\A#\s*sql: allow \S/

    def self.scan(dir)
      files = Dir.glob("**/*.rb", base: dir).grep_v(LEFT_OUT).sort
      files.flat_map { |file| read(file, File.read(File.join(dir, file), encoding: "UTF-8").scrub) }
    end

    def self.read(file, source)
      require "prism"
      parsed = Prism.parse(source)
      found = []
      methods(parsed.value) { |body| found.concat(Body.new(body).findings) }
      found.each { |finding| finding.file = file }
      allowed = allowed(parsed.comments)
      found.reject { |finding| allowed.intersect?([finding.line, finding.call_line]) }
    end

    # A comment allows its own line, or the next one when it stands alone.
    def self.allowed(comments)
      comments.select { |comment| comment.location.slice.match?(ALLOW) }
        .map { |comment| comment.location.start_line + (comment.trailing? ? 0 : 1) }
    end

    # The file itself, then each method: they don't see each other's variables.
    def self.methods(node, &)
      yield node if node.is_a?(Prism::ProgramNode) || node.is_a?(Prism::DefNode)
      node.compact_child_nodes.each { |child| methods(child, &) }
    end

    CONSTANTS = %i[constant_read_node constant_path_node].freeze
    # User is a class, and can answer anything. USERS is a value.
    def self.names_class?(node) = CONSTANTS.include?(node.type) && node.name.to_s.match?(/[a-z]/)

    # The variables of one method, and every value each gets there. Blocks have variables of
    # their own, so two blocks can use one name for different things.
    class Variables
      SCOPES = %i[def_node program_node block_node lambda_node].freeze
      NAMELESS = %i[forwarding_parameter_node no_keywords_parameter_node].freeze
      # Their block gets the elements of what they are called on.
      EACH = %i[each map collect flat_map filter_map each_with_index each_pair each_key each_value select filter reject sort_by tap then].freeze
      # They change the text or list they are called on, as any method with a ! does.
      CHANGE = %i[<< concat insert prepend replace push append unshift fill store []=].freeze
      # They answer a part of it, which can be changed in place too.
      PART = %i[[] fetch dig first last].freeze

      def initialize(root)
        @of = {}.compare_by_identity # each place that names a variable, and which one it is
        @values = Hash.new { |all, variable| all[variable] = [] }
        @unknown = {} # those that get a value elsewhere: what the method or block was called with
        @elements = {}.compare_by_identity # block parameters, and the list they come from
        @altered = {}
        @changes = []
        learn(root, [])
        @changes.each { |place, call| change(place, call) }
      end

      def values(node) = @values[@of[node]]
      def unknown?(node) = @unknown.key?(@of[node]) || values(node).empty?
      def same(node) = @of[node]
      # Changed by a block, as in sql.gsub!("?") { name }.
      def altered?(node) = @altered.key?(@of[node])

      private

      def learn(node, scopes)
        scopes = [*scopes, node.object_id] if SCOPES.include?(node.type)
        place(node, scopes)
        learn_call(node) if node.is_a?(Prism::CallNode)
        children = node.compact_child_nodes.grep_v(Prism::DefNode)
        children.each { |child| learn(child, scopes) }
      end

      def place(node, scopes)
        type = node.type
        if type.start_with?("local_variable_")
          @of[node] = [scopes[-1 - node.depth], node.name]
          values(node) << node.value if type.end_with?("_write_node")
          unknown(node) if type == :local_variable_target_node
        elsif type.end_with?("_parameter_node") && !NAMELESS.include?(type)
          @of[node] = [scopes.last, node.name]
          @elements.key?(node) ? values(node) << @elements[node] : unknown(node)
        end
      end

      def unknown(node) = @unknown[@of[node]] = true

      # COLUMNS.each { |column| … }: each column is one of them.
      def link(call)
        return unless EACH.include?(call.name) && call.receiver && !SqlText.names_class?(call.receiver)

        block = call.block
        parameters = block.parameters if block.is_a?(Prism::BlockNode)
        parameters = parameters.parameters if parameters.is_a?(Prism::BlockParametersNode)
        parameters.requireds.each { |parameter| @elements[parameter] = call.receiver } if parameters.is_a?(Prism::ParametersNode)
      end

      def learn_call(call)
        link(call)
        place = changed(call.receiver) if changes?(call)
        @changes << [place, call] if place
      end

      def changes?(call) = CHANGE.include?(call.name) || call.name.end_with?("!")

      # The variable behind sql << "a" << "b", (sql) << "a" and parts.last << "a".
      def changed(node)
        case node
        when Prism::LocalVariableReadNode then node
        when Prism::ParenthesesNode, Prism::StatementsNode then changed(node.compact_child_nodes.last)
        when Prism::CallNode then changed(node.receiver) if changes?(node) || PART.include?(node.name)
        end
      end

      # The variable gets what it is given, and so do its other names. A block can answer anything.
      def change(place, call)
        names(@of[place]).each do |variable|
          @values[variable].concat(call.arguments.arguments) if call.arguments
          @unknown[variable] = @altered[variable] = true if call.block
        end
      end

      # After other = sql, both are the same text.
      def names(variable, found = [])
        return found if found.include?(variable)

        found << variable
        own = @values[variable].filter_map { |value| @of[value] }
        others = @values.select { |_, values| values.any? { |value| @of[value] == variable } }.keys
        (own + others).each { |other| names(other, found) }
        found
      end
    end

    # The SQL in one method.
    class Body
      NUMBER = %i[to_i to_f].freeze
      # Spinoff.quote(name) makes text that is safe inside SQL, whatever it gets.
      QUOTE = %i[quote literal].freeze
      # They choose from what they are called on, so the first argument never becomes text.
      CHOOSE = %i[[] fetch dig *].freeze
      # They answer what their block does.
      MAP = %i[map collect flat_map filter_map].freeze
      FORMAT = %i[format sprintf].freeze
      # SQL is the short name from require "spinoff/sql".
      EXPRESSIONS = %w[Spinoff ::Spinoff SQL].freeze
      WRITTEN = %i[constant_read_node constant_path_node string_node symbol_node integer_node float_node nil_node].freeze
      TEXT = %i[string_node interpolated_string_node embedded_statements_node].freeze
      # Where the results of other code are: an if gives one of its branches, an array its elements.
      RESULTS = {
        array_node: %i[elements], parentheses_node: %i[body], if_node: %i[statements subsequent], unless_node: %i[statements else_clause],
        else_node: %i[statements], case_node: %i[conditions else_clause], when_node: %i[statements],
        or_node: %i[left right], and_node: %i[left right],
        interpolated_string_node: %i[parts], embedded_statements_node: %i[statements]
      }.freeze

      def initialize(root)
        @root = root
        @variables = Variables.new(root)
        @asking = []
      end

      def findings
        calls(@root).filter_map do |call|
          text = call.arguments&.arguments&.first
          next unless text && sends?(call, text)

          value = computed(text)
          Finding.new(nil, value.location.start_line, call.name, value.slice, call.message_loc.start_line) if value
        end
      end

      private

      def calls(node)
        node.compact_child_nodes.grep_v(Prism::DefNode).flat_map { |child| (child.is_a?(Prism::CallNode) ? [child] : []) + calls(child) }
      end

      def sends?(call, text) = SENDS.include?(call.name) || (RUNS.include?(call.name) && starts_as_sql?(text))

      def starts_as_sql?(node)
        return node.unescaped.match?(SQL) if node.is_a?(Prism::StringNode)

        first = parts(node)
        first = first.first(1) unless node.is_a?(Prism::LocalVariableReadNode)
        once(node, false) { first.any? { |part| starts_as_sql?(part) } }
      end

      # The first computed value in a text that this method writes. where(id) has none: it binds.
      def computed(text)
        return unless text?(text)
        # A text from the caller, with fixed text added.
        return if text.is_a?(Prism::LocalVariableReadNode) && !@variables.altered?(text) && parts(text).all? { |value| fixed?(value) }

        culprit(text)
      end

      # nil, or the smallest part of a text that is not fixed.
      def culprit(node)
        return if fixed?(node)
        return node unless text?(node) || made?(node)

        once(node, nil) { parts(node).lazy.filter_map { |part| culprit(part) }.first } || node
      end

      # What a value is one of, or is made of.
      def parts(node)
        case node
        when Prism::LocalVariableReadNode then @variables.values(node)
        when Prism::CallNode then [*node.receiver, *node.arguments&.arguments]
        when Prism::StatementsNode then node.body.last(1)
        else (RESULTS[node.type] || []).flat_map { |part| node.public_send(part) }.compact
        end
      end

      # Is it text, or a list of it, that this method writes?
      def text?(node)
        return true if TEXT.include?(node.type)
        return text_call?(node) if node.is_a?(Prism::CallNode)

        once(node, false) { parts(node).any? { |part| text?(part) } }
      end

      # "a".strip, format("a") and name + " = 1".
      def text_call?(call)
        from = call.receiver
        return FORMAT.include?(call.name) if from.nil?
        return true if text?(from)

        call.name == :+ && !expression?(from) && parts(call).any? { |part| text?(part) }
      end

      # Spinoff[:name] + "x" binds the text.
      def expression?(node) = node.is_a?(Prism::CallNode) && node.name == :[] && EXPRESSIONS.include?(node.receiver&.slice)

      # Answers otherwise when a variable is made from itself.
      def once(node, otherwise)
        return yield unless node.is_a?(Prism::LocalVariableReadNode)

        variable = @variables.same(node)
        return otherwise if @asking.include?(variable)

        begin
          @asking.push(variable)
          yield
        ensure
          @asking.pop
        end
      end

      # Is it known when the app is written, whoever calls it?
      def fixed?(value)
        return true if WRITTEN.include?(value.type)
        return safe?(value) || fixed_call?(value) if value.is_a?(Prism::CallNode)
        return false if value.is_a?(Prism::LocalVariableReadNode) ? @variables.unknown?(value) : !made?(value)

        once(value, true) { parts(value).all? { |part| fixed?(part) } }
      end

      def made?(value) = value.is_a?(Prism::StatementsNode) || RESULTS.key?(value.type)

      # Spinoff.quote(name), id.to_i, or ids.map { "?" }, whatever the ids are.
      def safe?(call)
        arguments = call.arguments
        return arguments.nil? if NUMBER.include?(call.name)
        return !arguments.nil? && !call.receiver.nil? if QUOTE.include?(call.name)

        MAP.include?(call.name) && !call.block.nil? && fixed_block?(call.block)
      end

      # Something made from a fixed value, such as COLUMNS.join(", ").
      def fixed_call?(call)
        from = call.receiver
        return false unless from ? fixed_receiver?(call, from) : FORMAT.include?(call.name)

        fixed_arguments?(call) && (call.block.nil? || fixed_block?(call.block))
      end

      # String.new is as fixed as "".
      def fixed_receiver?(call, from) = fixed?(from) && (!SqlText.names_class?(from) || (call.name == :new && from.slice == "String"))

      def fixed_arguments?(call)
        arguments = call.arguments ? call.arguments.arguments : []
        arguments.drop(CHOOSE.include?(call.name) ? 1 : 0).all? { |argument| fixed?(argument) }
      end

      def fixed_block?(block)
        return block.body.nil? || fixed?(block.body) if block.is_a?(Prism::BlockNode)

        block.expression.is_a?(Prism::SymbolNode) && NUMBER.include?(block.expression.unescaped.to_sym)
      end
    end
  end
end
