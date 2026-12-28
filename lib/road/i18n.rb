# frozen_string_literal: true

# Opt-in compiled translations and CLDR pluralization (English, Japanese, Ukrainian)
# for Road apps. Translation files (locales/*.json) compile into plain Ruby with
# `road i18n` (with `--check` for CI), so runtime lookup needs no YAML/JSON parsing
# and compiles natively with Spinel.
#
#   require "road/i18n"
#   require_relative "locales"
#
#   class App < Road
#     translations Locales, default: "en"
#
#     get "/cart" do
#       text t("cart.items", count: 2)
#     end
#   end
require_relative "../road"

class Road
  class I18n
    class MissingTranslation < StandardError; end
    class MissingInterpolation < StandardError; end

    PLURAL_KEYS = %w[zero one two few many other].freeze
    QVALUE = /\A(?:0(?:\.\d{1,3})?|1(?:\.0{1,3})?)\z/
    MAX_LANGS = 32

    attr_reader :default_locale

    # catalog: a module defining ::DATA (from `road i18n`) or a plain Hash[locale => Hash].
    def initialize(catalog, default_locale: "en")
      @data = catalog.is_a?(Hash) ? catalog : catalog::DATA
      @default_locale = default_locale.to_s
    end

    def locales = @data.keys

    # CLDR plural category for count in locale (en, ja, uk; others default to en rule).
    def self.plural_category(locale, count)
      lang = locale.to_s.downcase.split(/[-_]/, 2).first
      if lang == "ja"
        "other"
      elsif lang == "uk"
        return "other" unless count.is_a?(Integer)

        abs = count < 0 ? -count : count
        m10 = abs % 10
        m100 = abs % 100
        if m10 == 1 && m100 != 11
          "one"
        elsif m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)
          "few"
        elsif m10 == 0 || (m10 >= 5 && m10 <= 9) || (m100 >= 11 && m100 <= 14)
          "many"
        else
          "other"
        end
      else
        count.is_a?(Integer) && count == 1 ? "one" : "other"
      end
    end

    # Picks the best supported locale from an Accept-Language header, or default.
    def self.from_accept_language(header, available, default)
      return default if header.nil? || header.strip.empty? || available.empty?

      by_lower = {}
      by_primary = {}
      available.each do |loc|
        low = loc.to_s.downcase.tr("_", "-")
        by_lower[low] = loc
        primary = low.split("-", 2).first
        by_primary[primary] ||= loc
      end
      best_loc = nil
      best_q = 0.0
      count = 0
      header.split(",").each do |raw|
        break if count >= MAX_LANGS

        count += 1
        parts = raw.split(";")
        tag = parts[0].to_s.strip.downcase.tr("_", "-")
        next if tag.empty? || tag == "*"

        q = 1.0
        bad = false
        i = 1
        while i < parts.length
          p = parts[i].strip
          i += 1
          next if p.empty?

          eq = p.index("=")
          unless eq
            bad = true
            break
          end
          k = p[0, eq].strip.downcase
          v = p[eq + 1, p.length - eq - 1].strip
          next unless k == "q"

          unless QVALUE.match?(v)
            bad = true
            break
          end
          q = v.to_f
        end
        next if bad || q <= 0.0

        matched = by_lower[tag] || by_primary[tag.split("-", 2).first]
        next unless matched

        if q > best_q
          best_q = q
          best_loc = matched
        end
      end
      best_loc || default
    end

    def t(key, locale: nil, count: nil, default: nil, **vars)
      loc = (locale || @default_locale).to_s
      k = key.to_s
      entry = lookup(loc, k)
      resolved_loc = loc
      if entry.nil? && loc != @default_locale
        entry = lookup(@default_locale, k)
        resolved_loc = @default_locale
      end
      if entry.nil?
        return interpolate(default.to_s, count, vars, k) unless default.nil?

        raise MissingTranslation, "missing translation #{k.inspect} for locale #{loc.inspect}"
      end
      template = if entry.is_a?(Hash)
                   raise ArgumentError, "translation #{k.inspect} requires count:" if count.nil?

                   select_plural(entry, resolved_loc, count, k)
                 else
                   entry
                 end
      interpolate(template, count, vars, k)
    end

    private

    def lookup(locale, key)
      table = @data[locale]
      return table[key] if table && table.key?(key)

      primary = locale.split(/[-_]/, 2).first
      if primary && primary != locale
        ptable = @data[primary]
        return ptable[key] if ptable && ptable.key?(key)
      end
      nil
    end

    def select_plural(entry, locale, count, key)
      return entry["zero"] if count == 0 && entry.key?("zero")

      cat = I18n.plural_category(locale, count)
      return entry[cat] if entry.key?(cat)
      return entry["other"] if entry.key?("other")

      raise MissingTranslation, "missing plural form #{cat.inspect} for #{key.inspect} (#{locale})"
    end

    # Single-pass %{name} substitution so interpolated values are never re-expanded.
    def interpolate(template, count, vars, key)
      return template unless template.include?("%{")

      template.gsub(/%\{([a-zA-Z0-9_]+)\}/) do
        name = Regexp.last_match(1)
        if name == "count" && !count.nil?
          count.to_s
        elsif vars.key?(name.to_sym)
          vars[name.to_sym].to_s
        else
          raise MissingInterpolation, "missing interpolation argument %{#{name}} for #{key.inspect}"
        end
      end
    end
  end

  class << self
    def translations(catalog, default: "en") = @i18n = I18n.new(catalog, default_locale: default)

    def i18n = @i18n || raise(ArgumentError, "translations are off: call translations(Locales) in the app")

    def locale = CURRENT.locale || i18n.default_locale

    def locale=(value)
      CURRENT.locale = value.nil? ? nil : value.to_s
    end

    def t(key, locale: nil, count: nil, default: nil, **vars) = i18n.t(key, locale: locale || CURRENT.locale, count:, default:, **vars)
  end
end
