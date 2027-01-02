# Controllers' answers: render json:, plain: and html:, status:, head, redirect_to, an action
# without an answer, and the mistakes that raise.
require_relative "../../lib/road"
require_relative "../../lib/road/controllers"
require_relative "support"

$stdout.sync = true # the warnings of a 500 stay in their place

class Author
  def initialize(name) = @name = name
  def to_api = { name: @name, secret: nil }
end

class Account
  def to_h = { email: "ada@example.com", password_digest: "secret" }
end

Pages = Struct.new(:page, :total)

class AnswersController < Road::Controller
  def hash = render(json: { title: "Tea & <co>", tags: %i[a b], at: Time.at(0, 123_456, :usec), price: 1.5, none: nil })
  def record = render(json: Author.new("Ada"), status: :created, location: "/authors/1")
  def records = render(json: { authors: [Author.new("Ada"), Author.new("Bo")], pages: Pages.new(1, 9) })
  def no_to_api = render(json: { account: Account.new })
  def json_text = render(json: "[1,2]")
  def json_nil = render(json: nil)
  def json_list = render(json: [])
  def plain = render(plain: "Hello", status: 202)
  def page = render(html: "<p>Hi</p>", status: :unprocessable_entity)
  def teapot = head(:im_a_teapot)
  def gone = head(410)
  def made = head(:created, location: "/books/9")
  def away = redirect_to("/books?q=1")
  def see = redirect_to("/books", status: :see_other)
  def same_site = redirect_to("http://road.test/books")
  def other_site = redirect_to("https://example.com/", allow_other_host: true)
  def nothing = nil

  def early
    return head(:not_found) if params["id"].nil?

    render plain: "never"
  end

  def own_text = Road.text("from Road")
  def own_status = [Road.status(201), render(plain: "made")]
  def only_status = Road.status(202)
  def own_halt = Road.halt(403, { error: "no" })
  def twice = [render(plain: "a"), render(plain: "b")]
  def redirect_then_render = [redirect_to("/"), render(plain: "b")]
  def unsafe = redirect_to("https://example.com/")
  def unsafe_slashes = redirect_to("//example.com/")
  def unsafe_prefix = redirect_to("http://road.test.example.com/")
  def not_a_path = redirect_to(7)
  def bad_status = render(plain: "x", status: :creatd)
  def empty_render = render(status: 200)
  def xml = render(xml: "<a/>")
  def two_kinds = render(json: 1, plain: "1")
  def no_views = render(:new)
end

ANSWERS = %w[
  hash record records no_to_api json_text json_nil json_list plain page teapot gone made away see same_site other_site nothing early
  own_text own_status only_status own_halt twice redirect_then_render unsafe unsafe_slashes unsafe_prefix not_a_path bad_status empty_render
  xml two_kinds no_views
].freeze

class AnswersApp < Road
  ANSWERS.each { |name| get "/#{name}", to: "answers##{name}" }
  error { |e| text "#{e.class}: #{e.message}" }
end

ANSWERS.each { |name| show AnswersApp, name, "GET", "/#{name}", "host: road.test\r\n" }
