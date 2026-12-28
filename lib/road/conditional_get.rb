# frozen_string_literal: true

require_relative "../road"

class Road
  module ConditionalGet
    INVALID_TAG_BYTE = /[^\x21\x23-\x7e\x80-\xff]/n
    QUOTED_TAG = /"[\x21\x23-\x7e\x80-\xff]*"/n
    TAG_LIST = %r{\A[ \t]*(?:(?:W/)?"[\x21\x23-\x7e\x80-\xff]*"[ \t]*)?(?:,[ \t]*(?:(?:W/)?"[\x21\x23-\x7e\x80-\xff]*"[ \t]*)?)*\z}n

    def self.matches?(field, quoted_tag)
      field = field.b
      return true if field.match?(/\A[ \t]*\*[ \t]*\z/)
      # Validate the whole list before looking for a match. Commas can be part of a tag.
      return false unless field.match?(TAG_LIST)

      field.scan(QUOTED_TAG).include?(quoted_tag)
    end
  end

  class Request
    # Combine repeated field lines into one list. Rack has already combined them.
    def if_none_match
      return header("if-none-match") if @env

      values = []
      @head.split("\r\n").each do |line|
        name, value = line.split(":", 2)
        values << value if value && name.downcase == "if-none-match"
      end
      values.empty? ? nil : values.join(",")
    end
  end

  class << self
    # Call once the requested representation exists and access has been granted.
    def etag(tag, weak: false)
      method = request_method
      raise ArgumentError, "etag requires GET or HEAD" unless method == "GET" || method == "HEAD"
      raise ArgumentError, "invalid etag" unless tag.is_a?(String) && !tag.b.match?(ConditionalGet::INVALID_TAG_BYTE)
      return unless res.status == 200

      quoted_tag = "\"#{tag.b}\""
      set_header "etag", weak ? "W/#{quoted_tag}" : quoted_tag

      field = req.if_none_match
      if field && ConditionalGet.matches?(field, quoted_tag)
        res.headers.delete("content-length")
        halt 304
      end
      nil
    end
  end
end
