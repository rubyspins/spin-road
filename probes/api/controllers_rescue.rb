# rescue_from: which handler runs, as in Rails 8.1, in actions and hooks, by a parent's and by an
# error's cause, and the 400 for params that are missing.
require_relative "../../lib/road"
require_relative "../../lib/road/controllers"
require_relative "support"
$stdout.sync = true # the warnings of a 500 stay in their place

class NotFound < StandardError; end
class VeryLost < NotFound; end
class Wrapped < RuntimeError; end

class ErrorsController < Road::Controller
  rescue_from NotFound, with: :not_found
  rescue_from KeyError, IndexError, with: :bad_key
  before_action :check, only: :hook

  def lost = raise(VeryLost, "book 7")
  def key = {}.fetch("nope")
  def index_error = [].fetch(3)
  def hook = render(plain: "never")
  def missing = params.require(:book)
  def other = raise("nobody takes this")
  def halted = Road.halt(403, "stop")

  def caused
    raise NotFound, "the cause"
  rescue NotFound
    raise Wrapped, "the error"
  end

  private

  def check = raise(NotFound, "in a hook")
  def not_found(error) = render(json: { error: "not_found", message: error.message }, status: :not_found)
  def bad_key(error) = render(json: { error: error.class.name }, status: 400)
end

class StricterController < ErrorsController
  rescue_from StandardError, with: :anything

  private

  def anything(error) = render(plain: "anything: #{error.message}", status: 500)
end

class PlainController < Road::Controller
  def missing = params.expect(book: [:title])
end

ACTIONS = %w[lost key index_error hook missing other halted caused].freeze

class ErrorsApp < Road
  ACTIONS.each do |action|
    get "/errors/#{action}", to: "errors##{action}"
    get "/stricter/#{action}", to: "stricter##{action}"
  end
  get "/plain", to: "plain#missing"
end

ACTIONS.each do |action|
  show ErrorsApp, "errors##{action}", "GET", "/errors/#{action}"
  show ErrorsApp, "stricter##{action}", "GET", "/stricter/#{action}"
end
show ErrorsApp, "without a handler", "GET", "/plain"

def refused(label)
  yield
  puts "#{label}: accepted"
rescue ArgumentError => e
  puts "#{label}: #{e.message}"
end

class NoHandlerController < Road::Controller
  rescue_from NotFound, with: :nope
  def index = nil
end

class Refused < Road; end

refused("a handler that is missing") { Refused.get "/x", to: "no_handler#index" }
refused("a block") { NoHandlerController.rescue_from(NotFound) { nil } }
refused("not an error") { NoHandlerController.rescue_from String, with: :index }
refused("after the subclass's") { ErrorsController.rescue_from NotFound, with: :bad_key }
