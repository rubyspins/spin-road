# frozen_string_literal: true

# Opt-in HTML form helpers for Road apps. Escapes every attribute, label, value and error
# with Road.h, includes the CSRF hidden input on non-GET forms when sessions are active
# (or csrf:/csrf_token: is given), and preserves submitted values after a 422.
#
#   require "road/forms"
#
#   f = form_for(errors: errors)
#   f.form("/posts") do
#     f.field("title", "Title", required: true) +
#     f.field("body", "Body", type: "textarea", rows: 3) +
#     f.submit("Post")
#   end
require_relative "../road"

class Road
  class Form
    ATTR_NAME = /\A[A-Za-z][A-Za-z0-9_-]*\z/
    CSRF_INPUT_NAME = "_csrf"

    def initialize(values: {}, errors: {}, csrf: nil, csrf_token: nil, prefix: nil)
      @values = values || {}
      @errors = errors || {}
      @csrf = csrf
      @csrf_token = csrf_token
      @prefix = prefix
    end

    def open(action, method: "post", multipart: false, attrs: nil)
      m = method.to_s.downcase
      out = "<form method=\"#{Road.h(m)}\" action=\"#{Road.h(action)}\""
      out << ' enctype="multipart/form-data"' if multipart
      append_attrs(out, attrs)
      out << ">"
      if m != "get"
        if @csrf_token
          out << %(<input type="hidden" name="#{CSRF_INPUT_NAME}" value="#{Road.h(@csrf_token)}">)
        elsif @csrf
          out << @csrf.to_s
        end
      end
      out
    end

    def close = "</form>"

    def form(action, method: "post", multipart: false, attrs: nil)
      out = open(action, method:, multipart:, attrs:)
      out << yield(self).to_s if block_given?
      out << "</form>"
    end

    def field_id(name)
      base = name.to_s
      @prefix ? "#{@prefix}_#{base}" : base
    end

    def value(name, default = "")
      key = name.to_s
      @values.key?(key) ? @values[key].to_s : default.to_s
    end

    def error_for(name)
      return nil unless @errors.is_a?(Hash)

      msg = @errors[name.to_s]
      return nil if msg.nil?

      if msg.is_a?(Array)
        msg.empty? ? nil : msg.map(&:to_s).join(", ")
      else
        str = msg.to_s
        str.empty? ? nil : str
      end
    end

    def error_tag(name, css_class: "error")
      msg = error_for(name)
      return "" if msg.nil?

      %(<p class="#{Road.h(css_class)}" role="alert">#{Road.h(msg)}</p>)
    end

    def errors_summary(css_class: "error")
      list = []
      if @errors.is_a?(Array)
        @errors.each { |e| list << e.to_s unless e.to_s.empty? }
      elsif @errors.is_a?(Hash)
        @errors.each_value do |v|
          if v.is_a?(Array)
            v.each { |e| list << e.to_s unless e.to_s.empty? }
          elsif !v.nil? && !v.to_s.empty?
            list << v.to_s
          end
        end
      end
      return "" if list.empty?

      out = %(<ul class="#{Road.h(css_class)}" role="alert">)
      list.each { |e| out << "<li>#{Road.h(e)}</li>" }
      out << "</ul>"
    end

    def label(name, text, for_id: nil, attrs: nil)
      id = for_id || field_id(name)
      out = %(<label for="#{Road.h(id)}")
      append_attrs(out, attrs)
      out << ">#{Road.h(text)}</label>"
    end

    def input(name, type: "text", id: nil, value: nil, required: false, placeholder: nil,
              min: nil, max: nil, maxlength: nil, accept: nil, autocomplete: nil, attrs: nil)
      t = type.to_s
      fid = id || field_id(name)
      out = %(<input type="#{Road.h(t)}" id="#{Road.h(fid)}" name="#{Road.h(name)}")
      if t != "file"
        val = if !value.nil?
                value.to_s
              elsif t == "password"
                nil
              else
                self.value(name)
              end
        out << %( value="#{Road.h(val)}") unless val.nil?
      end
      out << " required" if required
      out << %( placeholder="#{Road.h(placeholder)}") unless placeholder.nil?
      out << %( min="#{Road.h(min)}") unless min.nil?
      out << %( max="#{Road.h(max)}") unless max.nil?
      out << %( maxlength="#{Road.h(maxlength)}") unless maxlength.nil?
      out << %( accept="#{Road.h(accept)}") unless accept.nil?
      out << %( autocomplete="#{Road.h(autocomplete)}") unless autocomplete.nil?
      out << ' aria-invalid="true"' if error_for(name)
      append_attrs(out, attrs)
      out << ">"
    end

    def textarea(name, id: nil, value: nil, rows: nil, placeholder: nil, required: false, attrs: nil)
      fid = id || field_id(name)
      val = value.nil? ? self.value(name) : value.to_s
      out = %(<textarea id="#{Road.h(fid)}" name="#{Road.h(name)}")
      out << %( rows="#{Road.h(rows)}") unless rows.nil?
      out << %( placeholder="#{Road.h(placeholder)}") unless placeholder.nil?
      out << " required" if required
      out << ' aria-invalid="true"' if error_for(name)
      append_attrs(out, attrs)
      out << ">#{Road.h(val)}</textarea>"
    end

    def select(name, options, id: nil, selected: nil, required: false, attrs: nil)
      fid = id || field_id(name)
      chosen = selected.nil? ? value(name) : selected.to_s
      out = %(<select id="#{Road.h(fid)}" name="#{Road.h(name)}")
      out << " required" if required
      out << ' aria-invalid="true"' if error_for(name)
      append_attrs(out, attrs)
      out << ">"
      options.each do |opt|
        opt_val = opt[0].to_s
        opt_label = opt[1].to_s
        sel = opt_val == chosen ? " selected" : ""
        out << %(<option value="#{Road.h(opt_val)}"#{sel}>#{Road.h(opt_label)}</option>)
      end
      out << "</select>"
    end

    def checkbox(name, value: "1", checked: nil, id: nil, attrs: nil)
      fid = id || field_id(name)
      is_checked = checked.nil? ? (self.value(name) == value.to_s) : checked
      out = %(<input type="checkbox" id="#{Road.h(fid)}" name="#{Road.h(name)}" value="#{Road.h(value)}")
      out << " checked" if is_checked
      out << ' aria-invalid="true"' if error_for(name)
      append_attrs(out, attrs)
      out << ">"
    end

    def field(name, label_text, type: "text", id: nil, value: nil, required: false, placeholder: nil,
              min: nil, max: nil, maxlength: nil, accept: nil, autocomplete: nil, rows: nil, attrs: nil)
      fid = id || field_id(name)
      err = error_tag(name)
      cls = err.empty? ? "field" : "field field-error"
      control = if type.to_s == "textarea"
                  textarea(name, id: fid, value:, rows:, placeholder:,
                    required:, attrs:)
                else
                  input(name, type:, id: fid, value:, required:,
                    placeholder:, min:, max:, maxlength:,
                    accept:, autocomplete:, attrs:)
                end
      %(<div class="#{cls}">#{label(name, label_text, for_id: fid)}#{control}#{err}</div>)
    end

    def submit(label_text = "Save", attrs: nil)
      out = +'<button type="submit"'
      append_attrs(out, attrs)
      out << ">#{Road.h(label_text)}</button>"
    end

    private

    def append_attrs(out, attrs)
      return if attrs.nil? || attrs.empty?

      attrs.each do |k, v|
        key = k.to_s
        raise ArgumentError, "invalid HTML attribute name: #{key.inspect}" unless ATTR_NAME.match?(key)
        next if v.nil? || v == false

        out << if v == true
                 " #{key}"
               else
                 %( #{key}="#{Road.h(v)}")
               end
      end
    end
  end

  class << self
    def form_for(values: nil, errors: {}, csrf: nil, csrf_token: nil, prefix: nil)
      vals = if values.nil?
               request_method == "GET" ? {} : form
             else
               values
             end
      token = csrf_token
      token = Road.current_csrf_token if token.nil? && csrf.nil?
      Form.new(values: vals, errors:, csrf:, csrf_token: token, prefix:)
    end
  end
end
