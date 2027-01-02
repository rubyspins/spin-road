# Controllers' params: by String or Symbol, require, permit and expect as Rails 8.1 answers the
# same calls, forms, JSON bodies with and without their root, uploads, and the 400s.
require_relative "../../lib/road"
require_relative "../../lib/road/controllers"
require_relative "support"
$stdout.sync = true # the warnings of a 500 stay in their place

# Takes values as a Spinoff::Model does.
class Record
  def initialize(values)
    @values = {}
    values.each { |name, value| @values[name.to_s] = value }
  end

  def to_api = @values
end

class ParamsController < Road::Controller
  CASES = {
    "sym" => ->(p) { [p[:title], p["title"], p[:book][:title], p.key?(:title), p.dig(:book, :title)] },
    "json_number" => ->(p) { p[:pages] },
    "req" => ->(p) { p.require(:book).permit(:title, :pages) },
    "req_str" => ->(p) { p.require("title") },
    "req_missing" => ->(p) { p.require(:nope) },
    "req_empty" => ->(p) { p.require(:empty) },
    "req_hash_empty" => ->(p) { p.require(:eh) },
    "req_false" => ->(p) { p.require(:no) },
    "req_list" => ->(p) { p.require(%i[title pages]) },
    "permit_hash_as_scalar" => ->(p) { p.permit(:book) },
    "permit_list_as_scalar" => ->(p) { p.permit(:tags) },
    "permit_list" => ->(p) { p.permit(tags: []) },
    "permit_list_of_hash" => ->(p) { p.permit(authors: []) },
    "permit_nested" => ->(p) { p.permit(:title, book: [:title]) },
    "permit_nested_single" => ->(p) { p.permit(book: :title) },
    "permit_nested_list" => ->(p) { p.permit(authors: [:name]) },
    "permit_nested_expl" => ->(p) { p.permit(authors: [[:name]]) },
    "permit_nested_scalar" => ->(p) { p.permit(title: [:x]) },
    "permit_any" => ->(p) { p.permit(book: {}) },
    "permit_list_scalar" => ->(p) { p.permit(title: []) },
    "expect" => ->(p) { p.expect(book: %i[title pages]) },
    "expect_scalar" => ->(p) { p.expect(:title) },
    "expect_hash_as_scalar" => ->(p) { p.expect(:book) },
    "expect_missing" => ->(p) { p.expect(book: [:nope]) },
    "expect_list_implicit" => ->(p) { p.expect(authors: [:name]) },
    "expect_list" => ->(p) { p.expect(authors: [[:name]]) },
    "expect_list_on_hash" => ->(p) { p.expect(book: [[:title]]) },
    "expect_two" => ->(p) { p.expect(:title, book: [:title]) },
    "expect_scalar_for_hash" => ->(p) { p.expect(title: [:x]) },
    "expect_tags" => ->(p) { p.expect(tags: []) },
    "fetch" => ->(p) { [p.fetch(:nope, 5), p.fetch(:title)] },
    "fetch_missing" => ->(p) { p.fetch(:nope) },
    "to_h_unpermitted" => lambda(&:to_h),
    "missing" => ->(p) { [p[:nope], p[:no], p[:none]] },
    "permit_null" => ->(p) { p.permit(:none, :no, :nope) },
    "merge" => ->(p) { p.permit(:title).merge(x: 1) },
    "slice" => ->(p) { p.slice(:title) },
    "keys" => ->(p) { p.keys.sort }
  }.freeze

  def go
    result = CASES[request.path.delete_prefix("/case/")].call(params)
    result = "unpermitted" if result.is_a?(Road::Params) && !result.permitted?
    render json: { r: result }
  end
end

class BooksController < Road::Controller
  def create = render(json: Record.new(params.expect(book: %i[title pages])), status: :created)
  def update = render(json: Record.new(params.permit(:id, :title)))
  def unsafe = render(json: Record.new(params))
  def sent = render(json: params.permit!)
  def upload = render(plain: "#{params[:book][:cover].filename} #{params.require(:book).permit(:cover).keys}")
end

class ParamsApp < Road
  ParamsController::CASES.each_key { |name| post "/case/#{name}", to: "params#go" }
  resources :books, only: %i[create update]
  post "/unsafe", to: "books#unsafe"
  post "/sent", to: "books#sent"
  post "/upload", to: "books#upload"
end

JSON_TYPE = "content-type: application/json\r\n"
FORM_TYPE = "content-type: application/x-www-form-urlencoded\r\n"
BODY = JSON.generate({ title: "T", pages: 3, no: false, none: nil, empty: "", eh: {}, tags: %w[a b], book: { title: "B", admin: true },
                       authors: [{ name: "A", x: 1 }, { name: "B" }] })

ParamsController::CASES.each_key { |name| show ParamsApp, name, "POST", "/case/#{name}", JSON_TYPE, BODY }
show ParamsApp, "form sym", "POST", "/case/sym", FORM_TYPE, "title=T&book[title]=B"
show ParamsApp, "form req", "POST", "/case/req?book[pages]=4", FORM_TYPE, "book[title]=B&book[admin]=1"
show ParamsApp, "query wins", "POST", "/case/sym?title=Q", JSON_TYPE, JSON.generate({ title: "J", book: { title: "x" } })

show ParamsApp, "JSON without its root", "POST", "/books", JSON_TYPE, '{"title":"Dune","pages":412,"admin":true}'
show ParamsApp, "JSON with its root", "POST", "/books", "content-type: application/json; charset=utf-8\r\n", '{"book":{"title":"Dune"},"title":"no"}'
show ParamsApp, "form", "POST", "/books", FORM_TYPE, "book[title]=Dune&book[pages]=412&book[admin]=1"
show ParamsApp, "nothing", "POST", "/books"
show ParamsApp, "not JSON", "POST", "/books", JSON_TYPE, "{"
show ParamsApp, "a JSON list", "POST", "/sent", JSON_TYPE, "[1,{\"a\":2}]"
show ParamsApp, "an empty body", "POST", "/sent", JSON_TYPE
show ParamsApp, "a broken form", "POST", "/sent", FORM_TYPE, "a=1&a[b]=2"
show ParamsApp, "the path wins", "PATCH", "/books/7?id=8", JSON_TYPE, '{"id":9,"title":"x"}'
show ParamsApp, "not permitted", "POST", "/unsafe", JSON_TYPE, '{"admin":true}'
parts = "--b\r\nContent-Disposition: form-data; name=\"book[title]\"\r\n\r\nT\r\n" \
        "--b\r\nContent-Disposition: form-data; name=\"book[cover]\"; filename=\"c.png\"\r\nContent-Type: image/png\r\n\r\nPNG\r\n--b--\r\n"
show ParamsApp, "an upload", "POST", "/upload", "content-type: multipart/form-data; boundary=b\r\n", parts
deep = parts.sub("book[cover]", "a#{"[b]" * 5000}")
show ParamsApp, "an upload nested too deeply", "POST", "/upload", "content-type: multipart/form-data; boundary=b\r\n", deep
