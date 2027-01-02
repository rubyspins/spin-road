class Road
  # The class that an app's ApplicationController inherits from. Each request gets a new one.
  class Controller
    # Spinel answers a send to self with a method of the same name from outside any class, so
    # the receiver is named.
    def self.call_on(controller, name) = controller.send(name)

    # Runs one action. The route has checked that it is a public method.
    def process(action) = Controller.call_on(self, action)

    private

    def params = Road.params
  end
end
