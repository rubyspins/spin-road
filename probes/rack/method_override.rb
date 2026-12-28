# frozen_string_literal: true

# CRuby Rack parity probe for method_override: verifies Rack::MockRequest dispatch,
# pre-read body_limit, final-route max_body 413, and zero-filter execution on 413.
require "rack/mock"
require_relative "../../lib/road"

class RackOverrideApp < Road
  method_override
  @filter_runs = 0
  class << self
    attr_accessor :filter_runs
  end

  before do
    RackOverrideApp.filter_runs += 1
  end

  put("/items/:id", max_body: 40) { |id| text "put #{id} #{request_method} #{form["name"]}" }
  delete("/items/:id", max_body: 25) { |id| text "delete #{id} #{request_method}" }
  post("/open", max_body: 20) { text "post #{req.body.bytesize}" }
  put("/open") { text "put #{req.body.bytesize}" }
end

mock = Rack::MockRequest.new(RackOverrideApp)
form_hdr = { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }

r1 = mock.post("/items/1", form_hdr.merge(input: "_method=put&name=ok"))
puts "rack put: #{r1.status} #{r1.body} filters=#{RackOverrideApp.filter_runs}"

before_413 = RackOverrideApp.filter_runs
r2 = mock.post("/items/1", form_hdr.merge(input: "_method=delete&pad=#{"x" * 20}"))
puts "rack delete over 25b: #{r2.status} #{r2.body.inspect} filters_added=#{RackOverrideApp.filter_runs - before_413}"

before_413 = RackOverrideApp.filter_runs
r3 = mock.post("/items/1", form_hdr.merge(input: "_method=put&name=#{"a" * 35}"))
puts "rack put over 40b: #{r3.status} #{r3.body.inspect} filters_added=#{RackOverrideApp.filter_runs - before_413}"

before_413 = RackOverrideApp.filter_runs
r4 = mock.post("/open", { "CONTENT_TYPE" => "application/json", input: "x" * 30 })
puts "rack non-form post over 20b: #{r4.status} #{r4.body.inspect} filters_added=#{RackOverrideApp.filter_runs - before_413}"

r5 = mock.post("/open", form_hdr.merge(input: "_method=put&pad=#{"a" * 40}"))
puts "rack unbounded put 56b: #{r5.status} #{r5.body}"
