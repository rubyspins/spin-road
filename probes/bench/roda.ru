# Roda with no plugins, as in its own benchmarks.
require "roda"
require_relative "items"

class RodaBench < Roda
  route do |r|
    response["content-type"] = "application/json"
    r.get "up" do
      BenchItems::UP
    end

    r.get "items", Integer do |id|
      BenchItems.find_json(id) || (response.status = 404
                                   "")
    end
  end
end

run RodaBench.freeze.app
