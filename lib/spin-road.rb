# The gem is spin-road; the library is road. Bundler.require loads a gem by its name, so
# this file lets a bare `gem "spin-road"` load Road. Write `require "road"` in code, and in
# a Spinel build, which resolves literal requires to lib/road.rb.
require_relative "road"
