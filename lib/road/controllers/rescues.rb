class Road
  # rescue_from, as in Rails: the last line that fits wins, a parent's come after the class's own,
  # and the error's cause is tried when nothing fits the error itself.
  #
  #   rescue_from Spinoff::ValidationFailed, with: :invalid
  class Controller
    class << self
      # Copied from the parent, and frozen there, as hooks are.
      def rescues = @rescues ||= self == Controller ? [] : superclass.rescues.freeze.dup

      def rescue_from(*errors, with: nil, &block)
        line = "rescue_from #{errors.join(", ")}"
        raise ArgumentError, "#{line} takes with: :a_method, not a block" if block || with.nil?
        raise ArgumentError, "#{line} comes too late: a subclass of #{self} has its handlers already. Write it in the class itself" if rescues.frozen?

        errors.each do |error|
          raise ArgumentError, "#{line} takes StandardError and its subclasses, not #{error}" unless error.is_a?(Class) && error <= StandardError

          rescues << [error, with]
        end
      end

      # Looked at when a route names the controller.
      def check_rescues
        rescues.each do |error, name|
          next if method_defined?(name) || private_method_defined?(name)

          raise ArgumentError, "#{self} has no method #{name}, which rescue_from #{error} names"
        end
      end
    end

    private

    # Runs the handler for this error, or for what caused it. False without one.
    def rescued?(error)
      until error.nil?
        found = self.class.rescues.reverse.find { |type, _name| error.is_a?(type) }
        if found
          Controller.call_on(self, found[1], error)
          return true
        end
        error = error.cause
      end
      false
    end
  end
end
