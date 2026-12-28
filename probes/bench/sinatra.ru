# Sinatra, classic production settings, request logging off.
require "sinatra/base"
require_relative "items"

class SinatraBench < Sinatra::Base
  set :environment, :production
  set :logging, false
  set :host_authorization, { permitted_hosts: [] }

  get "/up" do
    content_type "application/json"
    BenchItems::UP
  end

  get "/items/:id" do
    content_type "application/json"
    BenchItems.find_json(params["id"].to_i) || halt(404, "")
  end
end

run SinatraBench
