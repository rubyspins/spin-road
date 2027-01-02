# Loaded by `road profile` before the app, in the app's own process on CRuby. Every router and
# every Spinoff database gets the profiler as it is made, so one opened by the first request
# is measured too. Never required by an app.
require "spin_profiler"
require "road"

class Road
  module ProfileApp
    MAX_BYTES = 32 * 1024 * 1024
    SINK = SpinProfiler::Collector.new(run: "road-profile", capture_path: ENV.fetch("ROAD_PROFILE"), max_file_bytes: MAX_BYTES,
      capture_source: true, app_root: Dir.pwd)
    SINK.mark_attached
    at_exit { SpinProfiler.detach(SINK) }

    def new(...) = super.tap { |made| made.observer = SINK }

    Router.singleton_class.prepend(self)
    begin
      require "spinoff"
      Spinoff::Database.singleton_class.prepend(self)
    rescue LoadError
      nil # an app without Spinoff
    end
  end
end
