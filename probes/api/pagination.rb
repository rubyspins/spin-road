# road/pagination, with pages kept in memory: loading Spinoff's models takes most of the compile
# budget. bin/cli-check builds and tests an app that shows Spinoff's own pages.
require_relative "../../lib/road/pagination"
require_relative "../../lib/road/testing"

PagedBook = Struct.new(:id, :title)
BOOKS = (1..7).map { |id| PagedBook.new(id, "Book #{id}") }

# Answers what road/pagination asks of a Spinoff page.
class BookPage
  PER = 3

  attr_reader :number

  def initialize(number) = @number = number
  def rows = BOOKS.drop((@number - 1) * PER).first(PER)
  def last_page = (BOOKS.length + PER - 1) / PER
  def next_page = @number < last_page ? @number + 1 : nil
  def previous_page = @number > 1 ? @number - 1 : nil
end

class PagedApp < Road
  get "/books" do
    page = BookPage.new(page_number)
    previous_href = page_href(page.previous_page)
    next_href = page_href(page.next_page)
    links = +""
    links << %(<a href="#{Road.h(previous_href)}" rel="prev">Previous</a>) if previous_href
    links << %(<a href="#{Road.h(next_href)}" rel="next">Next</a>) if next_href
    html "#{page.rows.map(&:title).join(", ")} | #{page.number} of #{page.last_page} | #{links}"
  end

  get "/api/books" do
    page = BookPage.new(page_number)
    link_pages page
    page.rows.map(&:id)
  end

  get "/feed" do
    after = query["after"].to_i
    list = BOOKS.reverse
    list = list.select { |book| book.id < after } if after.between?(1, BOOKS.length)
    books = list.first(4) # one more than shown says whether more follow
    more = books.length > 3
    books = books.first(3)
    set_header "link", %(<#{query_with("after", books.last.id)}>; rel="next") if more
    books.map(&:id)
  end

  get "/query" do
    text [query_with("after", 120), query_with(:sort, nil), page_href(1), page_href(nil).inspect].join(" ")
  end
end

client = Road::Testing::Client.new(PagedApp)
show = lambda do |target|
  res = client.get(target)
  puts "#{target}: #{res.status} #{res.body} [#{res.header("link")}]"
end

show.call("/books")
show.call("/books?q=a+%26+b&tag[]=x&page=2&tag[]=y")
show.call("/books?page=3")
puts "-- not a page"
["", "0", "-1", "abc", "2abc", "1.5", "%FF", "99999999999999999999"].each { |number| show.call("/api/books?page=#{number}") }
puts "-- past the end"
show.call("/api/books?page=9")
show.call("/api/books?page=999999999999999999")
puts "-- headers"
show.call("/api/books?page=2")
show.call("/api/books?q=%3E%0D%0Ax:%201\"<'&flag&&page=1&page=2")
puts "-- by key"
show.call("/feed")
show.call("/feed?after=5")
show.call("/feed?after=2")
show.call("/feed?after=99")
puts "-- links"
show.call("/query")
show.call("/query?sort=title&page=4&after=7")
