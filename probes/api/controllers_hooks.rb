# Controllers' hooks, which run as Rails 8.1 runs the same classes: order, only: and except:,
# inheritance, naming one again, skipping, a hook that answers, and what stops the start.
require_relative "../../lib/road"
require_relative "../../lib/road/controllers"
require_relative "support"

class LogController < Road::Controller
  LOG = []

  before_action :first
  before_action :second, only: :show
  after_action :near
  after_action :far
  def index = answer("index")
  def show = answer("show")
  def quiet = log("quiet")

  private

  def answer(name) = [log(name), render(plain: name)]
  def log(name) = LOG << name
  def first = log("first")
  def second = log("second")
  def third = log("third")
  def near = log("near")
  def far = log("far")
  def authenticate = [log("authenticate"), head(:forbidden)]
end

class ChildController < LogController
  before_action :third
  before_action :first, only: :index # named again
  skip_before_action :second, only: :show
  skip_after_action :near, except: :index
end

class StopsController < LogController
  before_action :authenticate, except: %i[quiet]
  before_action :third
end

class GrandchildController < ChildController
  skip_before_action :first
end

class SharedController < LogController
  before_action :load, only: %i[index show]

  private

  def load = @book = "book #{params["id"]}"

  public

  def show = render(plain: @book)
end

# Hooks that answer without render or head.
class OwnStatusController < LogController
  before_action :refuse

  private

  def refuse = Road.status(401)
end

class OwnRedirectController < LogController
  before_action :leave

  private

  def leave = Road.res.redirect("/login")
end

ACTIONS = %w[index show quiet].freeze

class HooksApp < Road
  %w[log child stops grandchild shared own_status own_redirect].each do |name|
    ACTIONS.each { |action| get "/#{name}/#{action}", to: "#{name}##{action}" }
  end
end

%w[log child stops grandchild].each do |name|
  ACTIONS.each do |action|
    LogController::LOG.clear
    HooksApp.serve("GET", "/#{name}/#{action}", "", "", "", +"")
    puts "#{name}##{action}: #{LogController::LOG.join(" ")}"
  end
end
show HooksApp, "stopped", "GET", "/stops/index"
show HooksApp, "stopped by a status", "GET", "/own_status/index"
show HooksApp, "stopped by a redirect", "GET", "/own_redirect/index"
show HooksApp, "one request", "GET", "/shared/show?id=1"
show HooksApp, "and the next", "GET", "/shared/show?id=2"

def refused(label)
  yield
  puts "#{label}: accepted"
rescue ArgumentError => e
  puts "#{label}: #{e.message}"
end

class NoMethodController < Road::Controller
  before_action :nope
  def index = nil
end

class NoActionController < Road::Controller
  before_action :check, only: %i[index shwo]
  def index = nil

  private

  def check = nil
end

class SkipsNoActionController < LogController
  skip_before_action :first, except: %i[index qiuet]
end

# Methods outside any class with the names of an action, a hook and a handler: the controller's own run.
def listing = puts("the wrong listing")
def guard = puts("the wrong guard")
def failed(_error) = puts("the wrong failed")

class SameNamesController < Road::Controller
  before_action :guard
  rescue_from ArgumentError, with: :failed
  def listing = params["bad"] ? raise(ArgumentError, "bad") : render(plain: "listing for #{@reader}")

  private

  def guard = @reader = "ana"
  def failed(error) = render(plain: "failed: #{error.message}", status: :bad_request)
end

class SameNames < Road
  get "/listing", to: "same_names#listing"
end

show SameNames, "the names of outer methods", "GET", "/listing"
show SameNames, "and the handler", "GET", "/listing?bad=1"

class Refused < Road; end

refused("a hook without a method") { Refused.get "/x", to: "no_method#index" }
refused("only: a missing action") { Refused.get "/x", to: "no_action#index" }
refused("skip except: a missing action") { Refused.get "/x", to: "skips_no_action#index" }
refused("a hook after the subclass's") { LogController.before_action :third }
refused("a block") { NoActionController.before_action { nil } }
refused("skip one that is not there") { NoActionController.skip_before_action :other }
refused("around_action") { NoActionController.around_action :other }
