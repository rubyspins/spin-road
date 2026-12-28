# Road::Worker (probes/worker_check.rb): busy passes run back to back, an error is
# logged and the loop goes on, and SIGTERM stops it between passes with status 0.
require_relative "../lib/road/worker"

class Outbox
  def initialize
    @left = 3
    @calls = 0
  end

  def deliver
    @calls += 1
    raise "smtp down" if @calls == 5

    if @left > 0
      @left -= 1
      puts "sent one, #{@left} left"
      $stdout.flush
      return true
    end
    false
  end
end

outbox = Outbox.new
exit Road::Worker.new("outbox", interval: 0.1).run { outbox.deliver }
