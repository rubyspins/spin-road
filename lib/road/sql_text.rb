# Finds SQL text with a computed value in it, for road verify: where("name = '#{name}'") lets
# whoever wrote the name write SQL. It reads the app with Prism and runs nothing. Constants and
# what is made from them are fine. It looks inside one method at a time, so text that another
# method makes is not found. CRuby only, never required by an app.
class Road
  module SqlText
    Finding = Struct.new(:file, :line, :call, :value)

    # Spinoff sends the first argument of these as it stands.
    SENDS = %i[lit fetch_all fetch_values single_value each_row each_values where having].freeze
    # Other objects have these too, so only for a text that starts as SQL does.
    RUNS = %i[run write].freeze
    SQL = /\A\s*(?:select|insert|update|delete|with|create|alter|drop|pragma|replace|vacuum|analyze)\b/i
    # Nobody's input reaches these, or they are not the app's own code.
    LEFT_OUT = %r{\A(?:build|vendor|node_modules|test|spec|tmp|db/migrations)/}
    ALLOW = /#\s*sql: allow \S/

    def self.scan(dir)
      files = Dir.glob("**/*.rb", base: dir).grep_v(LEFT_OUT).sort
      files.flat_map { |file| read(file, File.read(File.join(dir, file), encoding: "UTF-8").scrub) }
    end

    def self.read(file, source)
      require "prism"
      lines = source.lines
      found = []
      methods(Prism.parse(source).value) { |body| found.concat(Body.new(body).findings) }
      found.each { |finding| finding.file = file }
        .reject { |finding| [finding.line - 1, finding.line - 2].any? { |i| i >= 0 && lines[i]&.match?(ALLOW) } }
    end

    # The file itself, then each method: they don't see each other's variables.
    def self.methods(node, &)
      yield node if node.is_a?(Prism::ProgramNode) || node.is_a?(Prism::DefNode)
      node.compact_child_nodes.each { |child| methods(child, &) }
    end

    # One method, and what its variables can be.
    class Body
      # They make text that is safe inside SQL, whatever they get.
      SAFE = %i[quote literal to_i to_f].freeze
      # They choose from what they are called on, so the argument never becomes text.
      CHOOSE = %i[[] fetch dig values_at * first last].freeze
      EACH = %i[map collect flat_map filter_map].freeze
      WRITTEN = %i[constant_read_node constant_path_node string_node symbol_node integer_node float_node nil_node].freeze
      # Where the results of other code are: an if gives one of its branches, an array its elements.
      RESULTS = {
        array_node: %i[elements], parentheses_node: %i[body], if_node: %i[statements subsequent], unless_node: %i[statements else_clause],
        else_node: %i[statements], case_node: %i[conditions else_clause], when_node: %i[statements], or_node: %i[left right], and_node: %i[left right]
      }.freeze

      def initialize(root)
        @root = root
        # A variable and every value it gets. A method's parameters get none here, so they are not fixed.
        @written = Hash.new { |all, name| all[name] = [] }
        @unknown = [] # variables that can be anything
        @asking = []
        learn(root)
      end

      def findings
        calls(@root).filter_map do |call|
          text = call.arguments&.arguments&.first
          next unless text && sends?(call, text)

          value = computed(text)
          Finding.new(nil, value.location.start_line, call.name, value.slice) if value
        end
      end

      private

      def inner(node) = node.compact_child_nodes.grep_v(Prism::DefNode)

      def calls(node) = inner(node).flat_map { |child| [*(child if child.is_a?(Prism::CallNode)), *calls(child)] }

      def learn(node)
        inner(node).each do |child|
          case child
          when Prism::LocalVariableWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode, Prism::LocalVariableOperatorWriteNode
            @written[child.name] << child.value
          when Prism::LocalVariableTargetNode then @unknown << child.name
          when Prism::BlockNode then learn_block(node, child)
          end
          learn(child)
        end
      end

      # COLUMNS.each { |column| … }: each column is one of them.
      def learn_block(call, block)
        parameters = block.parameters.is_a?(Prism::BlockParametersNode) ? block.parameters.parameters : nil
        (parameters&.requireds || []).grep(Prism::RequiredParameterNode).each do |parameter|
          from = call.receiver if call.is_a?(Prism::CallNode)
          from.nil? || names_class?(from) ? @unknown << parameter.name : @written[parameter.name] << from
        end
      end

      def sends?(call, text) = SENDS.include?(call.name) || (RUNS.include?(call.name) && beginning(text).match?(SQL))

      def beginning(text)
        case text
        when Prism::InterpolatedStringNode then beginning(text.parts.first)
        when Prism::StringNode then text.unescaped
        when Prism::CallNode then text.name == :+ ? beginning(text.receiver) : ""
        when Prism::LocalVariableReadNode then once(text) { @written[text.name].empty? ? "" : beginning(@written[text.name].first) } || ""
        else ""
        end
      end

      # The first computed value in a text that this method writes. where(id) has none: it binds.
      def computed(text)
        case text
        when Prism::InterpolatedStringNode then first(text.parts) { |part| inside(part) }
        when Prism::LocalVariableReadNode
          return if @unknown.include?(text.name) || beginning(text).empty?

          once(text) { first(@written[text.name]) { |value| side(value) } }
        when Prism::CallNode
          first([text.receiver, *text.arguments.arguments]) { |value| side(value) } if text.name == :+ && !beginning(text).empty?
        end
      end

      def first(nodes)
        nodes.each do |node|
          value = yield node
          return value if value
        end
        nil
      end

      def side(value) = text?(value) ? computed(value) : (value unless fixed?(value))

      def text?(value) = value.is_a?(Prism::InterpolatedStringNode) || (value.is_a?(Prism::CallNode) && value.name == :+ && !beginning(value).empty?)

      def inside(part)
        case part
        when Prism::EmbeddedStatementsNode then part.statements&.body&.last&.then { |value| side(value) }
        when Prism::EmbeddedVariableNode then part.variable
        when Prism::InterpolatedStringNode then computed(part)
        end
      end

      # A variable that is made from itself is asked about once.
      def once(variable)
        return if @asking.include?(variable.name)

        @asking.push(variable.name)
        begin
          yield
        ensure
          @asking.pop
        end
      end

      # Is it known when the app is written, whoever calls it?
      def fixed?(value)
        return true if value.nil? || WRITTEN.include?(value.type)

        case value
        when Prism::InterpolatedStringNode then computed(value).nil?
        when Prism::LocalVariableReadNode then fixed_variable?(value)
        when Prism::CallNode then safe?(value) || fixed_call?(value)
        when Prism::StatementsNode then fixed?(value.body.last)
        else fixed_results?(value)
        end
      end

      def fixed_results?(value)
        parts = RESULTS[value.type]
        !parts.nil? && parts.flat_map { |part| value.public_send(part) }.all? { |result| fixed?(result) }
      end

      def fixed_variable?(variable)
        return false if @unknown.include?(variable.name)
        return true if @asking.include?(variable.name)

        known = @written[variable.name]
        known.any? && once(variable) { known.all? { |value| fixed?(value) } }
      end

      # Spinoff.quote(name), id.to_i, or ids.map { "?" }, whatever the ids are.
      def safe?(call) = SAFE.include?(call.name) || (EACH.include?(call.name) && !call.block.nil? && fixed_block?(call.block))

      # Something made from a fixed value, such as COLUMNS.join(", ").
      def fixed_call?(call)
        from = call.receiver
        return false if from.nil? || names_class?(from) || !fixed?(from)

        fixed_arguments?(call) && (call.block.nil? || fixed_block?(call.block))
      end

      def fixed_arguments?(call)
        arguments = call.arguments ? call.arguments.arguments : []
        arguments.drop(CHOOSE.include?(call.name) ? 1 : 0).all? { |argument| fixed?(argument) }
      end

      def fixed_block?(block)
        return fixed?(block.body) if block.is_a?(Prism::BlockNode)

        block.expression.is_a?(Prism::SymbolNode) && SAFE.include?(block.expression.unescaped.to_sym)
      end

      # User is a class, and can answer anything. USERS is a value.
      def names_class?(node) = [Prism::ConstantReadNode, Prism::ConstantPathNode].include?(node.class) && node.name.to_s.match?(/[a-z]/)
    end
  end
end
