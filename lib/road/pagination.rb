# frozen_string_literal: true

# Opt-in helpers for lists in pages: reading the page number and writing the links. The rows
# come from Spinoff's page and after, or from any object with next_page and previous_page.
#
#   require "road/pagination"
#
#   class App < Road
#     get "/items" do
#       page = Item.order(:name).page(page_number)
#       link_pages page
#       html Views.items(page: page, previous_href: page_href(page.previous_page), next_href: page_href(page.next_page))
#     end
#   end
require_relative "../road"

class Road
  module Pagination
    # Larger page numbers count as this one, so number * per always fits an Integer.
    MAX_NUMBER = 1_000_000

    def self.number(value)
      return 1 if value.nil? || !Road.digits?(value)

      value.to_i.clamp(1, MAX_NUMBER)
    end

    # query_string with this parameter replaced, or left out for a nil value. Every other
    # pair stays, repeated names too, and is encoded again so it is safe in a header.
    def self.replace(query_string, name, value)
      pairs = []
      query_string.split("&").each do |pair|
        next if pair.empty?

        parts = pair.split("=", 2)
        key = Road.unescape(parts[0].to_s)
        pairs << "#{Road.query_component(key)}=#{Road.query_component(Road.unescape(parts[1].to_s))}" unless key == name
      end
      pairs << "#{Road.query_component(name)}=#{Road.query_component(value)}" unless value.nil?
      "?#{pairs.join("&")}"
    end
  end

  class << self
    # The page asked for with ?page=2: a whole number from 1. Without one, or with anything
    # that is not a number, it is 1.
    def page_number = Pagination.number(query["page"])

    # A link to another page of this list, keeping the other parameters: "?q=pen&page=3".
    # nil for a nil number, so page_href(page.next_page) is nil on the last page.
    def page_href(number)
      return nil if number.nil?

      query_with("page", number == 1 ? nil : number)
    end

    # This request's query with one parameter replaced, or left out for nil, as a link relative
    # to the current path: query_with("after", 120) is "?q=pen&after=120".
    def query_with(name, value) = Pagination.replace(req.query_string, name.to_s, value)

    # Sets a Link header with the next and previous page, for the clients of an API.
    def link_pages(page)
      links = []
      following = page_href(page.next_page)
      previous = page_href(page.previous_page)
      links << "<#{following}>; rel=\"next\"" unless following.nil?
      links << "<#{previous}>; rel=\"prev\"" unless previous.nil?
      set_header "link", links.join(", ") unless links.empty?
      nil
    end
  end
end
