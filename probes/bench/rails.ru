# Rails 8.1 API app in one file, production environment, logging off.
ENV["RAILS_ENV"] = "production"
require "rails"
require "action_controller/railtie"
require_relative "items"

class RailsBench < Rails::Application
  config.load_defaults 8.1
  config.api_only = true
  config.eager_load = true
  config.cache_classes = true
  config.consider_all_requests_local = false
  config.secret_key_base = "bench" * 8
  config.hosts.clear
  config.logger = Logger.new(nil)
  config.log_level = :fatal
  config.root = __dir__

  routes.append do
    get "/up", to: "items#up"
    get "/items/:id", to: "items#show"
  end
end

class ItemsController < ActionController::API
  def up = render json: BenchItems::UP

  def show
    body = BenchItems.find_json(params[:id].to_i)
    body ? render(json: body) : render(json: "", status: :not_found)
  end
end

RailsBench.initialize!
run RailsBench
