# frozen_string_literal: true

# Loads an app's file and finds its Road class, for the commands that read its routes
# (road routes, road paths). It runs the file's code. CRuby only.
class Road
  module AppLoader
    # The class named app_name, else the one Road class that entry defines, leaving out
    # classes that another one mounts. The block says which classes count.
    def self.load_app(entry, app_name, what = "Road app", &wanted)
      before = Road.subclasses
      load_entry(entry)
      return named(app_name) if app_name

      added = Road.subclasses - before
      candidates = added.empty? ? Road.subclasses : added
      candidates = candidates.select(&wanted) if wanted
      candidates = unmounted(candidates)
      raise ArgumentError, "no #{what} found in #{entry}" if candidates.empty?
      return candidates.first if candidates.length == 1

      raise ArgumentError, "multiple #{what}s (#{candidates.map(&:name).join(", ")}): pass --app CLASS"
    end

    def self.load_entry(entry)
      load File.expand_path(entry)
    rescue SystemExit
      raise ArgumentError, "#{entry} exits when it is loaded: name the file that defines the app, such as app.rb"
    end

    def self.named(app_name)
      klass = Object.const_defined?(app_name) ? Object.const_get(app_name) : nil
      raise ArgumentError, "#{app_name} is not a Road subclass" unless klass.is_a?(Class) && klass < Road

      klass
    end

    def self.unmounted(classes) = classes.reject { |inner| classes.any? { |outer| mounts?(outer, inner) } }.sort_by { |klass| klass.name.to_s }

    # mount shares the actions of the routes it copies, so a mounted class has none of its
    # own, and the app that mounts it has more routes, or longer paths.
    def self.mounts?(outer, inner)
      own = actions(inner)
      own.any? && (own - actions(outer)).empty? && (size(outer) <=> size(inner)) == 1
    end

    def self.actions(klass) = klass.router.table.map { |route| route.action.object_id }.uniq
    def self.size(klass) = [actions(klass).length, klass.router.table.sum { |route| route.declared_pattern.length }]
  end
end
