class Road
  # before_action, after_action and skip_before_action. Hooks are methods, usually private.
  # A subclass has those of its parents first. They run as in Rails: before_action in order,
  # until one of them answers, and after_action last to first, unless one did.
  #
  #   before_action :require_login, except: :index
  class Controller
    # One method that runs around some of the actions.
    class Hook
      attr_reader :kind, :name, :owner

      # only is nil for every action.
      def initialize(kind, name, only, except, owner)
        @kind = kind
        @name = name
        @only = only
        @except = except
        @owner = owner
      end

      def runs?(action) = (@only.nil? || @only.include?(action)) && !@except.include?(action)
      def same?(kind, name) = @kind == kind && @name == name
      def actions = (@only || []) + @except

      # This hook without the actions that only: names, or with no others than except:. Nil when
      # none is left.
      def skipping(only, except)
        return if only.nil? && except.empty?
        return Hook.new(@kind, @name, @only, @except + only, @owner) if only

        Hook.new(@kind, @name, @only ? @only & except : except, @except, @owner)
      end
    end

    class << self
      # Set when the class first names a hook or answers a request, so a parent's hooks belong
      # above its subclasses, where Ruby needs the parent anyway.
      def hooks = @hooks ||= self == Controller ? [] : superclass.hooks.dup

      def before_action(*names, only: nil, except: nil, &block) = add_hooks(:before, names, only, except, block)
      def after_action(*names, only: nil, except: nil, &block) = add_hooks(:after, names, only, except, block)
      def skip_before_action(*names, only: nil, except: nil) = skip_hooks(:before, names, only, except)
      def skip_after_action(*names, only: nil, except: nil) = skip_hooks(:after, names, only, except)

      def around_action(*) = raise(ArgumentError, "Road has no around_action: write around \"/books\" do |req, rest| ... end in the app's class")

      # Looked at when a route names the controller: every hook has its method, and the actions
      # that this class's own hooks name exist.
      def check_hooks
        hooks.each do |hook|
          unless method_defined?(hook.name) || private_method_defined?(hook.name)
            raise ArgumentError, "#{self} has no method #{hook.name}, which #{hook.kind}_action names"
          end
          next unless hook.owner == self

          missing = hook.actions.reject { |action| public_method_defined?(action) }
          raise ArgumentError, "#{hook.kind}_action :#{hook.name} names #{missing.join(", ")}, which #{self} does not have" unless missing.empty?
        end
      end

      private

      def add_hooks(kind, names, only, except, block)
        if block || names.empty?
          raise ArgumentError, "#{kind}_action takes the name of a method, not a block: #{kind}_action :check, and def check below private"
        end

        names.each do |name|
          hooks.reject! { |hook| hook.same?(kind, name) } # named again, it moves to the end, as in Rails
          hooks << Hook.new(kind, name, only && action_names(only), action_names(except), self)
        end
      end

      def skip_hooks(kind, names, only, except)
        names.each do |name|
          at = hooks.index { |hook| hook.same?(kind, name) }
          raise ArgumentError, "#{self} has no #{kind}_action :#{name} to skip" if at.nil?

          rest = hooks[at].skipping(only && action_names(only), action_names(except))
          rest ? hooks[at] = rest : hooks.delete_at(at)
        end
      end

      def action_names(value) = Controllers.list(value).map(&:to_sym)
    end

    private

    def run_before(action)
      self.class.hooks.each do |hook|
        next unless hook.kind == :before && hook.runs?(action)

        Controller.call_on(self, hook.name)
        return true if performed?
      end
      false
    end

    def run_after(action)
      self.class.hooks.reverse_each do |hook|
        Controller.call_on(self, hook.name) if hook.kind == :after && hook.runs?(action)
      end
    end
  end
end
