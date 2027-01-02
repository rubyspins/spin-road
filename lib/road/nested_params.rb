require_relative "../road"

class Road
  # Form names with brackets, as sent by browsers and Rack form clients.
  # This is opt-in; Request#form keeps its flat Hash of Strings.
  module NestedParams
    MAX_DEPTH = 16
    MAX_FIELDS = 4096
    FIELD = /\A([^\[\]]+)((?:\[[^\[\]]*\])*)\z/

    class Invalid < StandardError; end

    def self.parse(encoded)
      params = {}
      pairs = encoded.split("&", MAX_FIELDS + 1)
      raise Invalid, "too many form fields" if pairs.size > MAX_FIELDS

      pairs.each do |pair|
        next if pair.empty?

        raw_key, raw_value = pair.split("=", 2)
        key = Road.unescape(raw_key)
        value = Road.unescape(raw_value || "")
        assign(params, path(key), value)
      end
      params
    end

    # "book[authors][]" => ["book", "authors", ""]
    def self.path(key)
      expression = FIELD.match(key)
      raise Invalid, "invalid form field" unless expression

      path = [expression[1]] + expression[2].scan(/\[([^\[\]]*)\]/).flatten
      raise Invalid, "form field nested too deeply" if path.length > MAX_DEPTH

      path
    end

    def self.assign(object, path, value)
      key = path.first
      rest = path.drop(1)
      if rest.empty?
        raise Invalid, "conflicting form field" if object[key].is_a?(Hash) || object[key].is_a?(Array)

        object[key] = value
      elsif rest.first.empty?
        object[key] ||= []
        raise Invalid, "conflicting form field" unless object[key].is_a?(Array)

        append(object[key], rest.drop(1), value)
      else
        object[key] ||= {}
        raise Invalid, "conflicting form field" unless object[key].is_a?(Hash)

        assign(object[key], rest, value)
      end
    end

    def self.append(items, path, value)
      if path.empty?
        items << value
      elsif path.first.empty?
        nested = []
        append(nested, path.drop(1), value)
        items << nested
      else
        record = items.last
        if !record.is_a?(Hash) || assigned?(record, path)
          record = {}
          items << record
        end
        assign(record, path, value)
      end
    end

    def self.assigned?(object, path)
      path.each do |segment|
        return false unless object.is_a?(Hash) && object.key?(segment)

        object = object[segment]
      end
      true
    end
  end
end
