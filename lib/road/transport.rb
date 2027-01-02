# Socket transports for Road::Server. The event loop works on integer file
# descriptors and calls only these:
#
#   t.listen(server)     # the TCPServer every worker shares
#   t.wait(seconds)      # => Array of ready fds (the listener's included), empty on timeout
#   t.accept             # => a new client fd, -1 when none is pending, or -2 when the process
#                        #    or the system has no open file left for it
#   t.read(fd)           # => String of bytes read, "" when none yet, nil when the peer closed
#   t.write(fd, str)     # => true when every byte went out (blocking up to write_wait)
#   t.try_write(fd, str) # => bytes written (>= 0; 0 means EAGAIN), or -1 on error
#   t.watch_write(fd)    # also report fd in t.writable when the socket accepts writes
#   t.unwatch_write(fd)  # stop reporting fd in t.writable
#   t.unwatch_read(fd)   # stop reporting fd from wait: its peer has sent everything
#   t.writable           # => Array of writable fds from the last wait
#   t.finish(fd)         # end our side: the peer reads what was written, then the end. false when it is gone
#   t.close(fd)
#   t.peer(fd)           # => the client's IP address, or nil
#   t.watch(fd)          # also report fd from wait: a broadcast inbox (Road::Bus) or wake pipe
#
# Native builds use NativeTransport: epoll on Linux, kqueue on macOS and the BSDs,
# and raw accept/read/send on nonblocking descriptors, through a C fragment
# compiled into the binary. A connection costs its descriptor and nothing else:
# Spinel's IO objects keep a 16 KB read buffer and a stdio FILE per socket, which
# at 12,000 keep-alive connections was over 200 MB.
# A wake costs O(ready sockets), where IO.select costs O(open sockets).
#
# CRuby uses TCPSocket objects: with NIOTransport where the app has the nio4r gem, which Puma
# brings, else with SelectTransport, whose wait costs every open connection.
class Road
  class SelectTransport
    def initialize
      @server = nil
      @ios = {}
      @write_fds = {}
      @deaf = {} # fds whose peer has sent everything: still written to, no longer read
      @writable = []
      @rbuf = String.new(capacity: 16_384, encoding: Encoding::BINARY)
      @write_wait = 5.0
      @wake_r, @wake_w = IO.pipe # SIGTERM writes here, so a select in progress returns
    end

    # Ends a wait in progress; safe in a signal trap.
    def wake(deadline)
      @stop_at = deadline
      @wake_w.write_nonblock(".", exception: false)
    end

    attr_writer :write_wait

    def unlisten
      @ios.delete(@server.fileno) if @server
    end

    def listen(server, _wake_one = true)
      @server = server
      @ios[server.fileno] = server
    end

    def wait(timeout)
      write_ios = @write_fds.empty? ? nil : @write_fds.values
      read_ios = @deaf.empty? ? @ios.values : @ios.reject { |fd, _| @deaf.key?(fd) }.values
      ready = IO.select(read_ios + [@wake_r], write_ios, nil, timeout)
      @writable.clear
      return [] if ready.nil?

      @wake_r.read_nonblock(64, exception: false) if ready[0].delete(@wake_r)
      ready[1].each { |io| @writable << io.fileno } if ready[1]
      ready[0].map(&:fileno)
    end

    attr_reader :writable

    def watch_write(fd)
      io = @ios[fd]
      @write_fds[fd] = io if io
    end

    def unwatch_write(fd) = @write_fds.delete(fd)

    def unwatch_read(fd) = @deaf[fd] = true

    # Writes as many bytes as the socket accepts without blocking. Returns bytes written
    # (>= 0; 0 means try again when writable), or -1 when the peer closed or failed.
    def try_write(fd, str)
      io = @ios[fd]
      return -1 if io.nil?
      return 0 if str.empty?

      n = io.write_nonblock(str, exception: false)
      n == :wait_writable ? 0 : n
    rescue SystemCallError, IOError
      -1
    end

    def accept
      sock = @server.accept_nonblock(exception: false)
      return -1 if sock == :wait_readable

      @ios[sock.fileno] = sock
      sock.fileno
    rescue Errno::EMFILE, Errno::ENFILE, Errno::ENOBUFS, Errno::ENOMEM
      -2
    rescue SystemCallError
      -1 # the connection failed before it was accepted
    end

    def peer(fd)
      addr = @ios[fd].peeraddr(false)[3]
      addr.is_a?(String) ? Road.plain_ip(addr) : nil
    rescue SystemCallError, IOError, NoMethodError
      nil
    end

    # Reads into one reused String, so a big upload does not allocate one per read; the
    # server copies whatever it keeps past the next read (Server#event_loop).
    def read(fd)
      @ios[fd].read_nonblock(16_384, @rbuf, exception: false).then { |r| r == :wait_readable ? "" : r }
    rescue SystemCallError, IOError
      nil
    end

    # Writes every byte, waiting up to write_wait seconds (5) per stall for a slow reader,
    # as the native transport does. Linux calls a socket writable only once about a third of
    # its send buffer is free, so a reader can take bytes all through a wait that times out:
    # only a write that is then refused is a stall.
    def write(fd, str)
      io = @ios[fd]
      stall_at = nil
      while true
        return false if @stop_at && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @stop_at

        n = io.write_nonblock(str, exception: false)
        if n == :wait_writable
          # TERM can arrive inside a write. Wake the select and cap this
          # stall at the shutdown deadline, even on repeated readiness.
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          stall_at ||= now + @write_wait
          until_at = @stop_at && @stop_at < stall_at ? @stop_at : stall_at
          return false if until_at <= now

          ready = IO.select([@wake_r], [io], nil, until_at - now)
          @wake_r.read_nonblock(64, exception: false) if ready && ready[0].include?(@wake_r)
          next
        end
        stall_at = nil
        return true if n == str.bytesize

        str = str.byteslice(n, str.bytesize - n)
      end
    rescue SystemCallError, IOError
      false
    end

    def finish(fd)
      @ios[fd].close_write
      true
    rescue SystemCallError, IOError
      false
    end

    def close(fd)
      @write_fds.delete(fd)
      @deaf.delete(fd)
      io = @ios.delete(fd)
      return unless io

      begin
        io.close
      rescue StandardError
        nil
      end
    end
  end

  # The transport of a worker on CRuby, made after the fork: a selector is one process's own.
  def self.socket_transport = SelectTransport.new

  # The broadcast bus between forked processes (Road.broadcast): one AF_UNIX datagram
  # pair per worker. The worker reads its inbox end; any process sends to the other end.
  # A datagram arrives whole or not at all, and a send never blocks: when an inbox is
  # full the message is dropped and send returns false. The native Bus is below.
  module Bus
    MAX = 2000 # bytes per datagram, under macOS's default datagram limit (2048)
  end

  if RUBY_ENGINE != "spinel"
    module Bus
      IOS = {}

      # => [inbox fd, outbox fd]
      def self.pair
        a, b = UNIXSocket.pair(:DGRAM)
        [a, b].each do |io|
          io.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 262_144)
        rescue StandardError
          nil
        end
        [a, b].each do |io|
          io.setsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF, 262_144)
        rescue StandardError
          nil
        end
        IOS[a.fileno] = a
        IOS[b.fileno] = b
        [a.fileno, b.fileno]
      end

      def self.io(fd) = IOS[fd]

      def self.send(fd, bytes)
        IOS[fd].sendmsg_nonblock(bytes, exception: false).is_a?(Integer)
      rescue SystemCallError, IOError
        false
      end
    end

    # A non-blocking self-pipe for waking the event loop from another thread.
    # How many connections each worker has, for the others to read (Server#accept_quota).
    # Made before the fork: a file without a name, which the workers inherit.
    class WorkerCounts
      SIZE = 4 # bytes for each count

      def initialize(workers)
        path = Road.temp_path("workers")
        @file = File.open(path, File::RDWR | File::CREAT | File::EXCL, 0o600)
        File.delete(path)
        @bytes = workers * SIZE
        @file.pwrite("\0" * @bytes, 0)
      end

      def set(index, count) = @file.pwrite([count].pack("L"), index * SIZE)

      def fewest(except)
        counts = @file.pread(@bytes, 0).unpack("L*")
        counts.delete_at(except)
        counts.min || 0
      end
    end

    module WakePipe
      IOS = {}

      # => [read fd, write fd]
      def self.open
        r, w = IO.pipe
        IOS[r.fileno] = r
        IOS[w.fileno] = w
        [r.fileno, w.fileno]
      end

      def self.io(fd) = IOS[fd]

      def self.wake(fd)
        IOS[fd]&.write_nonblock(".", exception: false)
        true
      rescue SystemCallError, IOError
        false
      end

      def self.drain(fd)
        io = IOS[fd]
        return unless io

        loop do
          r = io.read_nonblock(256, exception: false)
          break if r == :wait_readable || r.nil?
        end
      rescue SystemCallError, IOError
        nil
      end

      def self.close(r_fd, w_fd)
        [r_fd, w_fd].each do |fd|
          io = IOS.delete(fd)
          next unless io

          begin
            io.close
          rescue StandardError
            nil
          end
        end
      end
    end

    # ROAD_TRANSPORT=select keeps IO.select where nio4r is installed.
    def self.socket_transport
      return SelectTransport.new if ENV["ROAD_TRANSPORT"] == "select"

      begin
        require_relative "nio_transport"
      rescue LoadError
        return SelectTransport.new
      end
      NIOTransport.new
    end

    class SelectTransport
      # Also report fd from wait: a broadcast inbox or wake pipe.
      def watch(fd)
        io = Road::Bus.io(fd) || Road::WakePipe.io(fd)
        @ios[fd] = io if io
      end
    end
  end
end

if RUBY_ENGINE == "spinel"
  module RoadNet
    ffi_source <<~C
      #include <errno.h>
      #include <fcntl.h>
      #include <poll.h>
      #include <time.h>
      #include <unistd.h>
      #include <sys/types.h>
      #include <sys/mman.h>
      #include <sys/socket.h>
      #include <netinet/in.h>
      #include <netinet/tcp.h>
      #include <arpa/inet.h>
      #define ROAD_MAX_EVENTS 512
      /* The client's address as text, "" when unknown. */
      static char road_peer_buf[INET6_ADDRSTRLEN];
      char *road_peer(int fd) {
        struct sockaddr_storage ss;
        socklen_t len = sizeof ss;
        road_peer_buf[0] = 0;
        if (getpeername(fd, (struct sockaddr *)&ss, &len) != 0) return road_peer_buf;
        if (ss.ss_family == AF_INET)
          inet_ntop(AF_INET, &((struct sockaddr_in *)&ss)->sin_addr, road_peer_buf, sizeof road_peer_buf);
        else if (ss.ss_family == AF_INET6)
          inet_ntop(AF_INET6, &((struct sockaddr_in6 *)&ss)->sin6_addr, road_peer_buf, sizeof road_peer_buf);
        return road_peer_buf;
      }
      #define ROAD_READ_SIZE 16384
      static char road_read_buf[ROAD_READ_SIZE + 1];
      static int road_read_state; /* 1 bytes, 0 none yet, -1 closed or failed */

      static void road_nonblock(int fd) {
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
      }

      /* Bytes from fd: the String is built from sp_ffi_bin_len. road_read_status
         tells "nothing yet" (EAGAIN) apart from a closed or failed connection. */
      const char *road_read(int fd) {
        ssize_t n;
        do { n = read(fd, road_read_buf, ROAD_READ_SIZE); } while (n < 0 && errno == EINTR);
        if (n > 0) { road_read_state = 1; sp_ffi_bin_len = (int)n; road_read_buf[n] = 0; return road_read_buf; }
        road_read_state = (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) ? 0 : -1;
        sp_ffi_bin_len = 0;
        road_read_buf[0] = 0;
        return road_read_buf;
      }
      int road_read_status(void) { return road_read_state; }

      /* Writes buf from off until the socket takes no more, then waits once, up to
         wait_ms, for a slow reader. Returns the new offset (len when all went out), or
         -1. It comes back after each wait, and on a signal, because Ruby's TERM trap
         runs only outside C. A wait that times out is a stall only if the next send is
         refused too: Linux reports POLLOUT only once about a third of the send buffer
         is free. */
      long road_write(int fd, const char *buf, long off, long len, int wait_ms) {
        int waited = 0;
        while (off < len) {
      #ifdef MSG_NOSIGNAL
          ssize_t n = send(fd, buf + off, (size_t)(len - off), MSG_NOSIGNAL);
      #else
          ssize_t n = send(fd, buf + off, (size_t)(len - off), 0);
      #endif
          if (n > 0) { off += n; if (waited) return off; continue; }
          if (n < 0 && errno == EINTR) return off;
          if (waited || n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) return -1;
          struct pollfd p; p.fd = fd; p.events = POLLOUT; p.revents = 0;
          int r = poll(&p, 1, wait_ms);
          if (r > 0 || (r < 0 && errno == EINTR)) return off; /* a signal is not a slow reader */
          if (r < 0) return -1;
          waited = 1;
        }
        return off;
      }

      /* Non-blocking single send: returns bytes sent (>0), 0 on EAGAIN, -1 on error. */
      long road_try_write(int fd, const char *buf, long len) {
        if (len <= 0) return 0;
        ssize_t n;
        do {
      #ifdef MSG_NOSIGNAL
          n = send(fd, buf, (size_t)len, MSG_NOSIGNAL);
      #else
          n = send(fd, buf, (size_t)len, 0);
      #endif
        } while (n < 0 && errno == EINTR);
        if (n > 0) return (long)n;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
        return -1;
      }

      /* How many connections each worker has, in memory they share after the fork. */
      static volatile int *road_counts;
      static int road_counts_len = 0;
      int road_counts_open(int n) {
        void *p = mmap(NULL, sizeof(int) * n, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) return -1;
        road_counts = (volatile int *)p;
        road_counts_len = n;
        return 0;
      }
      void road_count_set(int i, int count) { if (i < road_counts_len) road_counts[i] = count; }
      int road_counts_fewest(int except) {
        int least = -1;
        for (int i = 0; i < road_counts_len; i++)
          if (i != except && (least < 0 || road_counts[i] < least)) least = road_counts[i];
        return least < 0 ? 0 : least;
      }

      /* Non-blocking self-pipe for waking the event loop from pool threads. */
      static int road_pipe_out = -1;
      int road_pipe_open(void) {
        int p[2];
        if (pipe(p) != 0) return -1;
        for (int i = 0; i < 2; i++) {
          road_nonblock(p[i]);
          fcntl(p[i], F_SETFD, FD_CLOEXEC);
        }
        road_pipe_out = p[1];
        return p[0];
      }
      int road_pipe_writer(void) { return road_pipe_out; }
      int road_pipe_wake(int fd) {
        char b = 1;
        ssize_t n;
        do { n = write(fd, &b, 1); } while (n < 0 && errno == EINTR);
        return n > 0 ? 1 : 0;
      }
      int road_pipe_drain(int fd) {
        char buf[256];
        ssize_t n;
        do { n = read(fd, buf, sizeof buf); } while (n > 0 || (n < 0 && errno == EINTR));
        return 0;
      }

      int road_close(int fd) { return close(fd); }
      int road_finish(int fd) { return shutdown(fd, SHUT_WR) == 0 ? 1 : 0; }

      /* Road::Bus: an AF_UNIX datagram pair; road_bus_pair returns the inbox end and
         road_bus_outbox the other. Sends never block: a full inbox drops the message. */
      static int road_bus_out = -1;
      int road_bus_pair(void) {
        int sv[2];
        if (socketpair(AF_UNIX, SOCK_DGRAM, 0, sv) != 0) return -1;
        int size = 262144;
        for (int i = 0; i < 2; i++) {
          setsockopt(sv[i], SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
          setsockopt(sv[i], SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
          road_nonblock(sv[i]);
        }
        road_bus_out = sv[1];
        return sv[0];
      }
      int road_bus_outbox(void) { return road_bus_out; }
      int road_bus_send(int fd, const char *buf, long len) {
        ssize_t n;
        do { n = send(fd, buf, (size_t)len, 0); } while (n < 0 && errno == EINTR);
        return n == len ? 1 : 0;
      }

      static int road_accept_failed(void) {
        return errno == EMFILE || errno == ENFILE || errno == ENOBUFS || errno == ENOMEM ? -2 : -1;
      }

      static void road_client_opts(int fd) {
        int one = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
      #ifdef SO_NOSIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
      #endif
      }

      #ifdef __linux__
      #include <sys/epoll.h>
      /* glibc declares accept4 only under _GNU_SOURCE, and Spinel's runtime
         header has included <sys/socket.h> before this fragment. */
      extern int accept4(int, struct sockaddr *, socklen_t *, int);
      static struct epoll_event road_events[ROAD_MAX_EVENTS];
      int road_poll_open(void) { return epoll_create1(EPOLL_CLOEXEC); }
      /* exclusive: wake one of the processes sharing a listener, not all of them. */
      int road_poll_add(int set, int fd, int exclusive) {
        struct epoll_event e;
        e.events = EPOLLIN | (exclusive ? EPOLLEXCLUSIVE : 0);
        e.data.u64 = 0;
        e.data.fd = fd;
        return epoll_ctl(set, EPOLL_CTL_ADD, fd, &e);
      }
      int road_poll_wait(int set, int ms) {
        int n = epoll_wait(set, road_events, ROAD_MAX_EVENTS, ms);
        return n < 0 ? 0 : n;   /* a signal wakes the loop so traps run */
      }
      int road_poll_fd(int i) { return road_events[i].data.fd; }
      int road_poll_flags(int i) {
        unsigned int ev = road_events[i].events;
        int f = 0;
        if (ev & (EPOLLIN | EPOLLHUP | EPOLLERR)) f |= 1;
        if (ev & (EPOLLOUT | EPOLLHUP | EPOLLERR)) f |= 2;
        return f;
      }
      /* Watching for nothing removes fd: epoll reports a hangup even with no events set,
         which would spin the loop while a handler still works on its request. */
      int road_poll_watch(int set, int fd, int rd, int wr) {
        struct epoll_event e;
        e.events = (rd ? EPOLLIN : 0) | (wr ? EPOLLOUT : 0);
        e.data.u64 = 0;
        e.data.fd = fd;
        if (!rd && !wr) return epoll_ctl(set, EPOLL_CTL_DEL, fd, NULL);
        if (epoll_ctl(set, EPOLL_CTL_MOD, fd, &e) == 0) return 0;
        return errno == ENOENT ? epoll_ctl(set, EPOLL_CTL_ADD, fd, &e) : -1;
      }
      int road_poll_del(int set, int fd) { return epoll_ctl(set, EPOLL_CTL_DEL, fd, NULL); }
      int road_accept(int lfd) {
        int fd;
        do { fd = accept4(lfd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC); } while (fd < 0 && errno == EINTR);
        if (fd < 0) return road_accept_failed();
        road_client_opts(fd);
        return fd;
      }
      #else
      #include <sys/event.h>
      static struct kevent road_events[ROAD_MAX_EVENTS];
      int road_poll_open(void) { return kqueue(); }
      int road_poll_add(int set, int fd, int exclusive) {
        struct kevent k;
        (void)exclusive;
        EV_SET(&k, fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
        return kevent(set, &k, 1, NULL, 0, NULL);
      }
      int road_poll_wait(int set, int ms) {
        struct timespec ts;
        ts.tv_sec = ms / 1000;
        ts.tv_nsec = (long)(ms % 1000) * 1000000L;
        int n = kevent(set, NULL, 0, road_events, ROAD_MAX_EVENTS, &ts);
        return n < 0 ? 0 : n;
      }
      int road_poll_fd(int i) { return (int)road_events[i].ident; }
      int road_poll_flags(int i) { return road_events[i].filter == EVFILT_WRITE ? 2 : 1; }
      int road_poll_watch(int set, int fd, int rd, int wr) {
        struct kevent k;
        if (!rd) { /* fails harmlessly when it is gone already */
          EV_SET(&k, fd, EVFILT_READ, EV_DELETE, 0, 0, NULL);
          kevent(set, &k, 1, NULL, 0, NULL);
        }
        EV_SET(&k, fd, EVFILT_WRITE, wr ? EV_ADD : EV_DELETE, 0, 0, NULL);
        return kevent(set, &k, 1, NULL, 0, NULL);
      }
      int road_poll_del(int set, int fd) {
        struct kevent k;
        EV_SET(&k, fd, EVFILT_READ, EV_DELETE, 0, 0, NULL);
        return kevent(set, &k, 1, NULL, 0, NULL);
      }
      int road_accept(int lfd) {
        int fd;
        do { fd = accept(lfd, NULL, NULL); } while (fd < 0 && errno == EINTR);
        if (fd < 0) return road_accept_failed();
        road_nonblock(fd);
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        road_client_opts(fd);
        return fd;
      }
      #endif
      /* The shared listener goes nonblocking: a worker woken with another one
         gets EAGAIN from accept instead of blocking its loop. */
      int road_listen(int lfd) { road_nonblock(lfd); return 0; }
    C
    ffi_func :road_listen, [:int], :int
    ffi_func :road_accept, [:int], :int
    ffi_func :road_peer, [:int], :str
    ffi_func :road_read, [:int], :binstr
    ffi_func :road_read_status, [], :int
    ffi_func :road_write, %i[int binstr long long int], :long
    ffi_func :road_try_write, %i[int binstr long], :long
    ffi_func :road_close, [:int], :int
    ffi_func :road_finish, [:int], :int
    ffi_func :road_poll_open, [], :int
    ffi_func :road_poll_add, %i[int int int], :int
    ffi_func :road_poll_wait, %i[int int], :int, blocking: true
    ffi_func :road_poll_fd, [:int], :int
    ffi_func :road_poll_flags, [:int], :int
    ffi_func :road_poll_watch, %i[int int int int], :int
    ffi_func :road_poll_del, %i[int int], :int
    ffi_func :road_bus_pair, [], :int
    ffi_func :road_bus_outbox, [], :int
    ffi_func :road_bus_send, %i[int binstr long], :int
    ffi_func :road_counts_open, [:int], :int
    ffi_func :road_count_set, %i[int int], :void
    ffi_func :road_counts_fewest, [:int], :int
    ffi_func :road_pipe_open, [], :int
    ffi_func :road_pipe_writer, [], :int
    ffi_func :road_pipe_wake, [:int], :int
    ffi_func :road_pipe_drain, [:int], :int
  end

  class Road
    class NativeTransport
      def initialize
        @set = RoadNet.road_poll_open
        @listener = -1
        @ready = []
        @writable = []
        @writing = {} # fds watched for writability
        @deaf = {} # fds whose peer has sent everything: no longer watched for reading
        @write_wait = 5.0
        @stop_at = 0.0 # the shutdown deadline, once the server is stopping
      end

      # wake_one: a new connection wakes one worker, not all of them. Workers that share
      # connections evenly all have to hear of it, so that the one with the fewest can take it.
      def listen(server, wake_one = true)
        @listener = server.fileno
        RoadNet.road_listen(@listener)
        RoadNet.road_poll_add(@set, @listener, wake_one ? 1 : 0)
      end

      def wait(timeout)
        n = RoadNet.road_poll_wait(@set, (timeout * 1000).to_i)
        @ready.clear
        @writable.clear
        i = 0
        while i < n
          fd = RoadNet.road_poll_fd(i)
          flags = RoadNet.road_poll_flags(i)
          @ready << fd if (flags & 1) != 0
          @writable << fd if (flags & 2) != 0
          i += 1
        end
        @ready
      end

      attr_reader :writable

      def watch_write(fd)
        @writing[fd] = true
        RoadNet.road_poll_watch(@set, fd, @deaf.key?(fd) ? 0 : 1, 1)
      end

      def unwatch_write(fd)
        @writing.delete(fd)
        RoadNet.road_poll_watch(@set, fd, @deaf.key?(fd) ? 0 : 1, 0)
      end

      def unwatch_read(fd)
        @deaf[fd] = true
        RoadNet.road_poll_watch(@set, fd, 0, @writing.key?(fd) ? 1 : 0)
      end

      def accept
        fd = RoadNet.road_accept(@listener)
        RoadNet.road_poll_add(@set, fd, 0) if fd >= 0
        fd
      end

      def peer(fd)
        addr = RoadNet.road_peer(fd)
        addr.empty? ? nil : Road.plain_ip(addr)
      end

      def read(fd)
        chunk = RoadNet.road_read(fd)
        status = RoadNet.road_read_status
        return nil if status < 0

        status == 0 ? "" : chunk
      end

      def write(fd, str)
        size = str.bytesize
        sent = 0
        while sent < size
          wait = @write_wait
          if @stop_at > 0
            left = @stop_at - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            return false if left <= 0

            wait = left if left < wait
          end
          sent = RoadNet.road_write(fd, str, sent, size, (wait * 1000).ceil)
          return false if sent < 0
        end
        true
      end

      def try_write(fd, str) = RoadNet.road_try_write(fd, str, str.bytesize)

      # Seconds a write waits for a reader that has stopped reading.
      attr_writer :write_wait

      # A signal already ends kevent, epoll_wait and a write's poll early (EINTR).
      def wake(deadline) = (@stop_at = deadline)

      # Stops watching the listener (the server is stopping); the caller closes it.
      def unlisten
        RoadNet.road_poll_del(@set, @listener) if @listener >= 0
        @listener = -1
      end

      # close(2) also drops the descriptor from the epoll/kqueue set.
      def finish(fd) = RoadNet.road_finish(fd) == 1

      def close(fd)
        @writing.delete(fd)
        @deaf.delete(fd)
        RoadNet.road_close(fd)
      end

      def watch(fd) = RoadNet.road_poll_add(@set, fd, 0)
    end

    module Bus
      def self.pair
        inbox = RoadNet.road_bus_pair
        [inbox, RoadNet.road_bus_outbox]
      end

      def self.send(fd, bytes) = RoadNet.road_bus_send(fd, bytes, bytes.bytesize) == 1
    end

    # How many connections each worker has, for the others to read (Server#accept_quota).
    # Made before the fork.
    class WorkerCounts
      def initialize(workers)
        raise "cannot share memory between workers" if RoadNet.road_counts_open(workers) < 0
      end

      def set(index, count) = RoadNet.road_count_set(index, count)
      def fewest(except) = RoadNet.road_counts_fewest(except)
    end

    module WakePipe
      def self.open
        r = RoadNet.road_pipe_open
        [r, RoadNet.road_pipe_writer]
      end

      def self.wake(fd) = RoadNet.road_pipe_wake(fd) == 1
      def self.drain(fd) = RoadNet.road_pipe_drain(fd)

      def self.close(r_fd, w_fd)
        RoadNet.road_close(r_fd) if r_fd >= 0
        RoadNet.road_close(w_fd) if w_fd >= 0
      end
    end
  end
end
