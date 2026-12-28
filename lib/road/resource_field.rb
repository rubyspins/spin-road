# frozen_string_literal: true

# One field of `road generate resource`: parses FIELD:TYPE[?] specs, validates names and
# types, and emits Spinoff migration, Spinoff::Model column, validation and HTML form code.
# Its attributes (name, type, null, default, limit) match Spinoff::ModelColumn so model
# generation (spin-off) and resource generation share the same column descriptor.
# CRuby only, never required by an app.
require "json"

class Road
  class ResourceField
    NAME = /\A[a-z][a-z0-9_]{0,39}\z/
    TYPES = %i[string text integer float boolean date datetime json].freeze
    # Columns owned by the table or methods on Spinoff::Model / Object.
    RESERVED = %w[
      id created_at updated_at db table table_name rows dataset columns errors valid
      save update delete destroy refresh pk to_h to_api set stored new class send
      object_id freeze dup clone
    ].freeze

    STRING_LIMIT = 255

    attr_reader :name, :type, :null, :default, :limit

    # Builds a ResourceField from a Hash or any Spinoff::ModelColumn-shaped object
    # (responding to name, type, null, default, limit) so spin-off's model emitter and
    # Road's resource generator share one column descriptor.
    def self.from_descriptor(desc)
      if desc.is_a?(Hash)
        name = desc[:name] || desc["name"]
        type = (desc[:type] || desc["type"]).to_sym
        null = desc.key?(:null) ? desc[:null] : desc.fetch("null", true)
        default = desc.key?(:default) ? desc[:default] : desc["default"]
        limit = desc.key?(:limit) ? desc[:limit] : desc["limit"]
      else
        name = desc.name
        type = desc.type.to_sym
        null = desc.null
        default = desc.default
        limit = desc.limit
      end
      new(name: name.to_s, type:, null: !!null, default:, limit:)
    end

    # Emits a literal `Spinoff::Model` column macro from any descriptor.
    def self.column_declaration(desc)
      field = desc.is_a?(self) ? desc : from_descriptor(desc)
      opts = []
      opts << "null: false" unless field.null
      opts << "default: #{field.default.inspect}" unless field.default.nil?
      opts << "limit: #{field.limit}" if field.limit && !(field.type == :string && field.limit == STRING_LIMIT)
      suffix = opts.empty? ? "" : ", #{opts.join(", ")}"
      "column :#{field.name}, :#{field.type}#{suffix}"
    end

    def self.parse_all(specs)
      return [nil, "at least one FIELD:TYPE is required (for example title:string body:text)"] if specs.empty?

      fields = []
      seen = {}
      specs.each do |spec|
        field, problem = parse(spec)
        return [nil, problem] if problem
        return [nil, "duplicate field name #{field.name.inspect}"] if seen[field.name]

        seen[field.name] = true
        fields << field
      end
      [fields, nil]
    end

    def self.parse(spec)
      parts = spec.split(":", -1)
      unless (parts.length == 2 || parts.length == 3) && !parts[0].empty? && !parts[1].empty?
        return [nil, "expected FIELD:TYPE or FIELD:TYPE:optional (got #{spec.inspect}); supported types: #{TYPES.join(", ")}"]
      end

      raw_name, raw_type, modifier = parts
      unless NAME.match?(raw_name)
        return [nil, "a field name is lowercase letters, digits and _, starting with a letter, up to 40 (got #{raw_name.inspect})"]
      end
      return [nil, "field name #{raw_name.inspect} is reserved by Spinoff::Model or the table key: choose another"] if RESERVED.include?(raw_name)

      null = raw_type.end_with?("?")
      type_name = null ? raw_type.delete_suffix("?") : raw_type
      if modifier
        unless modifier == "optional" || modifier == "nullable"
          return [nil, "unknown modifier #{modifier.inspect} for #{raw_name}: use :optional for nullable fields"]
        end

        null = true

      end
      type = type_name.to_sym
      unless TYPES.include?(type)
        return [nil, "unknown field type #{raw_type.inspect} for #{raw_name}: supported types are #{TYPES.join(", ")} (add :optional for nullable)"]
      end

      limit = type == :string ? 255 : nil
      [new(name: raw_name, type:, null:, default: nil, limit:), nil]
    end

    def initialize(name:, type:, null: false, default: nil, limit: nil)
      @name = name
      @type = type
      @null = null
      @default = default
      @limit = limit
    end

    def null? = @null
    def required? = !@null
    def label = @name.split("_").map(&:capitalize).join(" ")

    def to_h = { name: @name, type: @type, null: @null, default: @default, limit: @limit }

    def migration_line
      sql_type = @type == :json ? :text : @type
      opts = []
      opts << "null: false" unless @null
      opts << "default: #{@default.inspect}" unless @default.nil?
      suffix = opts.empty? ? "" : ", #{opts.join(", ")}"
      "t.#{sql_type} :#{@name}#{suffix}"
    end

    def column_line = self.class.column_declaration(self)

    def api_expr
      case @type
      when :date, :datetime then %(stored(#{@name.inspect}))
      else @name
      end
    end

    def form_value_expr
      case @type
      when :date, :datetime then %(record.stored(#{@name.inspect}).to_s)
      when :boolean then %(record.#{@name} ? "1" : "0")
      when :json then %(record.#{@name}.nil? ? "" : JSON.generate(record.#{@name}))
      else %(record.#{@name}.to_s)
      end
    end

    # Ruby lines inside `def self.permit(body, partial: false)` for this field.
    def permit_json_lines
      key = @name.inspect
      sym = ":#{@name}"
      lines = ["    if body.key?(#{key})", "      raw = body[#{key}]"]
      lines.concat(json_value_lines(sym, key))
      unless @null
        lines << "    elsif !partial"
        lines << "      fields[#{key}] = \"is required\""
      end
      lines << "    end"
      lines
    end

    # Ruby lines inside `def self.permit_form(form, partial: false)` for this field.
    def permit_form_lines
      key = @name.inspect
      sym = ":#{@name}"
      lines = ["    if form.key?(#{key})", "      raw = form[#{key}].to_s"]
      lines.concat(form_value_lines(sym, key))
      unless @null
        lines << "    elsif !partial"
        lines << "      fields[#{key}] = \"is required\""
      end
      lines << "    end"
      lines
    end

    # ERB snippet inside views/<plural>/form.erb for this field.
    def form_control_erb
      key = @name.inspect
      lbl = label.inspect
      req = @null ? "" : ", required: true"
      case @type
      when :text
        %(  <%== form.field(#{key}, #{lbl}, type: "textarea", rows: 4#{req}) %>)
      when :json
        %(  <%== form.field(#{key}, #{lbl}, type: "textarea", rows: 3#{req}) %>)
      when :integer
        %(  <%== form.field(#{key}, #{lbl}, type: "number"#{req}) %>)
      when :float
        %(  <%== form.field(#{key}, #{lbl}, type: "number", attrs: {step: "any"}#{req}) %>)
      when :date
        %(  <%== form.field(#{key}, #{lbl}, type: "date"#{req}) %>)
      when :boolean
        [
          '  <div class="field">',
          %(    <input type="hidden" name="#{@name}" value="0">),
          %(    <%== form.checkbox(#{key}, value: "1", checked: form.value(#{key}) == "1" || form.value(#{key}) == "true") %>),
          %(    <%== form.label(#{key}, #{lbl}) %>),
          %(    <%== form.error_tag(#{key}) %>),
          "  </div>"
        ].join("\n")
      else
        %(  <%== form.field(#{key}, #{lbl}#{req}) %>)
      end
    end

    def sample_create
      case @type
      when :string then "First #{@name}"
      when :text then "Sample #{@name} text"
      when :integer then 42
      when :float then 3.5
      when :boolean then true
      when :date then "2026-12-15"
      when :datetime then "2026-12-15 10:30:00.000000"
      when :json then { "ok" => true }
      end
    end

    def sample_update
      case @type
      when :string then "Updated #{@name}"
      when :text then "Updated #{@name} text"
      when :integer then 99
      when :float then 7.25
      when :boolean then false
      when :date then "2026-12-20"
      when :datetime then "2026-12-20 12:00:00.000000"
      when :json then { "ok" => false }
      end
    end

    def sample_invalid_json
      case @type
      when :string, :text then @null ? 123 : " "
      when :integer, :float, :boolean then "invalid"
      when :date then "not-a-date"
      when :datetime then "not-a-time"
      when :json then nil
      end
    end

    def sample_form_create
      case @type
      when :boolean then "1"
      when :json then JSON.generate(sample_create)
      else sample_create.to_s
      end
    end

    def sample_form_update
      case @type
      when :boolean then "0"
      when :json then JSON.generate(sample_update)
      else sample_update.to_s
      end
    end

    def sample_invalid_form
      case @type
      when :string, :text then " "
      when :integer, :float, :boolean then "invalid"
      when :date then "not-a-date"
      when :datetime then "not-a-time"
      when :json then "{broken"
      end
    end

    private

    def json_value_lines(sym, key)
      null_branch = @null ? "      if raw.nil?\n        attrs[#{sym}] = nil" : "      if raw.nil?\n        fields[#{key}] = \"is required\""
      case @type
      when :string
        [
          null_branch,
          "      elsif !raw.is_a?(String)",
          "        fields[#{key}] = \"must be text\"",
          "      elsif raw.strip.empty?",
          @null ? "        attrs[#{sym}] = nil" : "        fields[#{key}] = \"is required\"",
          "      elsif raw.strip.length > 255",
          "        fields[#{key}] = \"is longer than 255 characters\"",
          "      else",
          "        attrs[#{sym}] = raw.strip",
          "      end"
        ]
      when :text
        [
          null_branch,
          "      elsif !raw.is_a?(String)",
          "        fields[#{key}] = \"must be text\"",
          "      elsif raw.strip.empty?",
          @null ? "        attrs[#{sym}] = nil" : "        fields[#{key}] = \"is required\"",
          "      else",
          "        attrs[#{sym}] = raw.strip",
          "      end"
        ]
      when :integer
        [
          null_branch,
          "      elsif raw.is_a?(Integer)",
          "        attrs[#{sym}] = raw",
          "      else",
          "        fields[#{key}] = \"must be a whole number\"",
          "      end"
        ]
      when :float
        [
          null_branch,
          "      elsif raw.is_a?(Float) || raw.is_a?(Integer)",
          "        attrs[#{sym}] = raw.to_f",
          "      else",
          "        fields[#{key}] = \"must be a number\"",
          "      end"
        ]
      when :boolean
        [
          null_branch,
          "      elsif raw == true || raw == false",
          "        attrs[#{sym}] = raw",
          "      else",
          "        fields[#{key}] = \"must be true or false\"",
          "      end"
        ]
      when :date
        [
          null_branch,
          "      elsif raw.is_a?(String) && raw.match?(/\\A\\d{4}-\\d\\d-\\d\\d\\z/)",
          "        begin",
          "          attrs[#{sym}] = Date.iso8601(raw)",
          "        rescue Date::Error",
          "          fields[#{key}] = \"must be a YYYY-MM-DD date\"",
          "        end",
          "      else",
          "        fields[#{key}] = \"must be a YYYY-MM-DD date\"",
          "      end"
        ]
      when :datetime
        [
          null_branch,
          "      elsif raw.is_a?(String) && raw.match?(/\\A\\d{4}-\\d\\d-\\d\\d[ T]\\d\\d:\\d\\d:\\d\\d(?:\\.\\d{1,6})?Z?\\z/)",
          "        begin",
          "          attrs[#{sym}] = Spinoff.time(raw)",
          "        rescue ArgumentError",
          "          fields[#{key}] = \"must be an ISO 8601 timestamp\"",
          "        end",
          "      else",
          "        fields[#{key}] = \"must be an ISO 8601 timestamp\"",
          "      end"
        ]
      when :json
        [
          null_branch,
          "      else",
          "        attrs[#{sym}] = raw",
          "      end"
        ]
      end
    end

    def form_value_lines(sym, key)
      blank_branch = @null ? "      if raw.strip.empty?\n        attrs[#{sym}] = nil" : "      if raw.strip.empty?\n        fields[#{key}] = \"is required\""
      case @type
      when :string
        [
          blank_branch,
          "      elsif raw.strip.length > 255",
          "        fields[#{key}] = \"is longer than 255 characters\"",
          "      else",
          "        attrs[#{sym}] = raw.strip",
          "      end"
        ]
      when :text
        [
          blank_branch,
          "      else",
          "        attrs[#{sym}] = raw.strip",
          "      end"
        ]
      when :integer
        [
          blank_branch,
          "      elsif raw.strip.match?(/\\A-?\\d{1,18}\\z/)",
          "        attrs[#{sym}] = raw.strip.to_i",
          "      else",
          "        fields[#{key}] = \"must be a whole number\"",
          "      end"
        ]
      when :float
        [
          blank_branch,
          "      elsif raw.strip.match?(/\\A-?\\d+(?:\\.\\d+)?\\z/)",
          "        attrs[#{sym}] = raw.strip.to_f",
          "      else",
          "        fields[#{key}] = \"must be a number\"",
          "      end"
        ]
      when :boolean
        [
          blank_branch,
          "      elsif raw == \"1\" || raw == \"true\"",
          "        attrs[#{sym}] = true",
          "      elsif raw == \"0\" || raw == \"false\"",
          "        attrs[#{sym}] = false",
          "      else",
          "        fields[#{key}] = \"must be true or false\"",
          "      end"
        ]
      when :date
        [
          blank_branch,
          "      elsif raw.strip.match?(/\\A\\d{4}-\\d\\d-\\d\\d\\z/)",
          "        begin",
          "          attrs[#{sym}] = Date.iso8601(raw.strip)",
          "        rescue Date::Error",
          "          fields[#{key}] = \"must be a YYYY-MM-DD date\"",
          "        end",
          "      else",
          "        fields[#{key}] = \"must be a YYYY-MM-DD date\"",
          "      end"
        ]
      when :datetime
        [
          blank_branch,
          "      elsif raw.strip.match?(/\\A\\d{4}-\\d\\d-\\d\\d[ T]\\d\\d:\\d\\d:\\d\\d(?:\\.\\d{1,6})?Z?\\z/)",
          "        begin",
          "          attrs[#{sym}] = Spinoff.time(raw.strip)",
          "        rescue ArgumentError",
          "          fields[#{key}] = \"must be an ISO 8601 timestamp\"",
          "        end",
          "      else",
          "        fields[#{key}] = \"must be an ISO 8601 timestamp\"",
          "      end"
        ]
      when :json
        [
          blank_branch,
          "      else",
          "        begin",
          "          attrs[#{sym}] = JSON.parse(raw)",
          "        rescue JSON::ParserError",
          "          fields[#{key}] = \"must be valid JSON\"",
          "        end",
          "      end"
        ]
      end
    end
  end
end
