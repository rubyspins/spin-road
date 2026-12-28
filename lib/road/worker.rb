# frozen_string_literal: true

# Road::Worker: the loop of an app's own background process (a mail sender, an outbox
# relay), with the server's SIGTERM semantics. Opt-in: require "road/worker".
#
#   worker = Road::Worker.new("mail", interval: 0.5)
#   exit worker.run { Confirmations.deliver_pending > 0 }
#
# The block runs again at once while it returns true (there may be more work), and
# after interval seconds otherwise. An error it raises goes to stderr and counts as
# idle. SIGTERM or SIGINT lets the pass in progress finish, starts no other, and run
# returns 0 within 50 ms of the pass ending; a repeated signal changes nothing. Run it
# under your process manager beside Road::Server, or use Server#every for a job that
# belongs inside the server's process tree.
class Road
  class Worker
    STEP = 0.05

    attr_reader :name, :passes

    def initialize(name, interval: 1.0)
      @name = name
      @interval = interval.to_f
      @stopping = false
      @passes = 0
    end

    def stopping? = @stopping

    # Ends the loop after the pass in progress; safe in a signal trap.
    def stop = @stopping = true

    # Runs the block until stopped. Returns the exit status, 0.
    def run(&block)
      @work = block
      Signal.trap("TERM") { stop }
      Signal.trap("INT") { stop }
      $stdout.puts "#{@name}: started"
      $stdout.flush
      until @stopping
        busy = pass
        next if busy

        rest
      end
      $stdout.puts "#{@name}: stopped"
      $stdout.flush
      0
    end

    private

    def pass
      @passes += 1
      @work.call == true
    rescue StandardError => e
      warn "#{@name}: #{e.message} (#{e.class})"
      $stderr.flush
      false
    end

    def rest
      until_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @interval
      while !@stopping && (left = until_at - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
        sleep(left < STEP ? left : STEP)
      end
    end
  end
end
