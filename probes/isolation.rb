# Native + CRuby thread isolation probe (extends probes/rack/isolation.rb to Road::Router#serve
# and road/threads): overlapping requests across apps, routes, signed cookie sessions, cookies,
# parameters, errors, nested calls, observers, and Road::SQLiteSessions never cross threads.
# CRuby and native outputs must match byte for byte.
require_relative "../lib/road"
require_relative "../lib/road/session"
require_relative "../lib/road/server_sessions"
require_relative "../lib/road/sqlite"
require_relative "../lib/road/sqlite_sessions"
require_relative "../lib/road/threads"

LIMIT = 5
SECRET = "0123456789abcdef0123456789abcdef-native-isolation"
SQLITE_PATH = ARGV[0] || "build/isolation-sessions.sqlite3"

[SQLITE_PATH, "#{SQLITE_PATH}-wal", "#{SQLITE_PATH}-shm"].each do |f|
  File.delete(f) if File.exist?(f)
end

class Gate
  def initialize
    @entered = Queue.new
    @resume = Queue.new
  end

  def park
    @entered << true
    raise "gate timed out" if @resume.pop(timeout: LIMIT).nil?
  end

  def wait_inside
    raise "wait_inside timed out" if @entered.pop(timeout: LIMIT).nil?
  end

  def release = @resume << true
end

GATE_LOCK = Mutex.new
GATES = {}

def get_gate(name)
  return nil if name.nil? || name.empty?
  GATE_LOCK.synchronize { GATES[name] }
end

def set_gate(name, gate)
  GATE_LOCK.synchronize { GATES[name] = gate }
end

# Thread-safe observer that tracks per-thread span balance under concurrent requests.
class ThreadSafeObserver
  def initialize
    @lock = Mutex.new
    @stacks = {}
    @orphans = 0
    @requests = 0
    @phases = 0
  end

  def hello(_host, _capabilities) = nil

  def request_start(_method, _route)
    tid = Road.thread_id
    @lock.synchronize do
      @requests += 1
      (@stacks[tid] ||= []) << "request"
    end
  end

  def request_finish(_status, _outcome)
    tid = Road.thread_id
    @lock.synchronize do
      st = @stacks[tid]
      if st.nil? || st.empty? || st.last != "request"
        @orphans += 1
      else
        st.pop
      end
    end
  end

  def phase_start(_name)
    tid = Road.thread_id
    @lock.synchronize do
      @phases += 1
      (@stacks[tid] ||= []) << "phase"
    end
  end

  def phase_finish(_outcome)
    tid = Road.thread_id
    @lock.synchronize do
      st = @stacks[tid]
      if st.nil? || st.empty? || st.last != "phase"
        @orphans += 1
      else
        st.pop
      end
    end
  end

  def summary
    @lock.synchronize do
      open_spans = 0
      @stacks.each_value { |st| open_spans += st.length }
      "requests=#{@requests} orphans=#{@orphans} open=#{open_spans} phases_positive=#{@phases > 0}"
    end
  end
end

class Accounts < Road
  sessions secret: SECRET, cookie: "accounts.session"
  default_headers "x-app" => "accounts"
  error { |e| text "accounts failed: #{e.message} on #{path}" }

  get "/users/:id" do |id|
    set_header "x-user", id
    session["user"] = id
    set_cookie "seen", id
    phase("work") { get_gate(req.query["gate"])&.park }
    text "user #{id} path=#{path} q=#{query["tag"]} session=#{session["user"]}"
  end

  get "/boom" do
    get_gate(req.query["gate"])&.park
    raise "kaboom #{query["n"]}"
  end

  get "/memo/:id" do |id|
    memo(:who) { id }
    get_gate(req.query["gate"])&.park
    text "memo=#{memo(:who) { "again" }}"
  end

  get "/nested" do
    raw = Catalog.serve("GET", "/items/7", "", "", "", +"")
    head, body = raw.split("\r\n\r\n", 2)
    x_item = ""
    head.split("\r\n").each do |line|
      x_item = line.split(":", 2)[1].strip if line.downcase.start_with?("x-item:")
    end
    set_header "x-inner", x_item
    text "outer path=#{path} inner=#{body}"
  end
end

class Catalog < Road
  default_headers "x-app" => "catalog"

  get "/items/:id(int)" do |id|
    set_header "x-item", id.to_s
    get_gate(req.query["gate"])&.park
    text "item #{id} path=#{path}"
  end
end

SQLITE_STORE = Road::SQLiteSessions.new(SQLITE_PATH)
SQLITE_STORE.install

class SqliteSite < Road
  server_sessions SQLITE_STORE, cookie: "srv.session", max_age: 3600

  get "/login/:name" do |name|
    login_session(name)
    session["who"] = name
    get_gate(req.query["gate"])&.park
    text "logged=#{session["who"]} account=#{session_account}"
  end

  get "/whoami" do
    text "who=#{session["who"]} account=#{session_account}"
  end
end

class ParsedHttp
  attr_reader :status, :headers, :cookies, :body

  def initialize(raw)
    head, body = raw.split("\r\n\r\n", 2)
    @body = body || ""
    lines = head.split("\r\n")
    @status = lines[0].split(" ", 3)[1].to_i
    @headers = {}
    @cookies = []
    i = 1
    while i < lines.length
      k, v = lines[i].split(":", 2)
      if k && v
        kl = k.downcase
        val = v.strip
        if kl == "set-cookie"
          @cookies << val
        else
          @headers[kl] = val
        end
      end
      i += 1
    end
  end

  def cookie_names = @cookies.map { |c| c.split(";")[0].split("=")[0] }
  def cookie_named(name) = @cookies.find { |c| c.start_with?("#{name}=") }
end

def hit(app, target, cookie = nil)
  path, query = target.split("?", 2)
  head = cookie ? "cookie: #{cookie}\r\n" : ""
  ParsedHttp.new(app.serve("GET", path, query || "", head, "", +""))
end

def parked(app, target, name)
  gate = Gate.new
  set_gate(name, gate)
  sep = target.include?("?") ? "&" : "?"
  t = Thread.new { hit(app, "#{target}#{sep}gate=#{name}") }
  gate.wait_inside
  [t, gate]
end

def finish(pair)
  pair[1].release
  pair[0].value
end

$failures = 0
def check(label, actual, expected)
  if actual == expected
    puts "ok   #{label}"
  else
    $failures += 1
    puts "FAIL #{label}\n     expected #{expected.inspect}\n     actual   #{actual.inspect}"
  end
end

OBS = ThreadSafeObserver.new
Accounts.observer = OBS

# 1. Cross-app overlap: A parks, B runs, A resumes.
p1 = parked(Accounts, "/users/ada?tag=x", "a")
b = hit(Catalog, "/items/42")
check "other app during park: status", b.status, 200
check "other app during park: body", b.body, "item 42 path=/items/42"
check "other app during park: headers", [b.headers["x-app"], b.headers["x-item"], b.headers["x-user"]], ["catalog", "42", nil]
check "other app during park: no cookies", b.cookies.empty?, true
ra = finish(p1)
check "parked request: body", ra.body, "user ada path=/users/ada q=x session=ada"
check "parked request: headers", [ra.headers["x-app"], ra.headers["x-user"], ra.headers["x-item"]], ["accounts", "ada", nil]
check "parked request: own cookies", ra.cookie_names, ["seen", "accounts.session"]

# 2. Same app, same route, different captures and sessions.
p2 = parked(Accounts, "/users/grace?tag=g", "same")
b2 = hit(Accounts, "/users/linus?tag=l")
check "same route during park: body", b2.body, "user linus path=/users/linus q=l session=linus"
check "same route during park: header", b2.headers["x-user"], "linus"
ra2 = finish(p2)
check "same route after park: body", ra2.body, "user grace path=/users/grace q=g session=grace"
check "same route after park: header", ra2.headers["x-user"], "grace"
grace = ra2.cookie_named("accounts.session").split(";")[0]
linus = b2.cookie_named("accounts.session").split(";")[0]
check "sessions stay apart", grace == linus, false

# 2b. memo keeps one value per request, per thread.
p_memo = parked(Accounts, "/memo/ada", "memo")
check "memo during park", hit(Accounts, "/memo/linus").body, "memo=linus"
check "memo after park", finish(p_memo).body, "memo=ada"

# 3. Session cookie read back while another request is parked.
p3 = parked(Accounts, "/users/hopper", "cookie")
b3 = hit(Catalog, "/items/5", grace)
ra3 = finish(p3)
check "session cookie survives overlap", ra3.body, "user hopper path=/users/hopper q= session=hopper"
check "catalog ignores accounts session", b3.cookies.empty?, true

# 4. Nested call inside a route, alone and while another request is parked.
n1 = hit(Accounts, "/nested")
check "nested call: outer keeps its context", [n1.body, n1.headers["x-inner"], n1.headers["x-app"]],
      ["outer path=/nested inner=item 7 path=/items/7", "7", "accounts"]
p4 = parked(Catalog, "/items/3", "nest")
n2 = hit(Accounts, "/nested")
ra4 = finish(p4)
check "nested call during park", n2.body, "outer path=/nested inner=item 7 path=/items/7"
check "parked request after nested call", [ra4.body, ra4.headers["x-app"], ra4.headers["x-inner"]], ["item 3 path=/items/3", "catalog", nil]

# 5. Eight overlapping requests released in reverse order.
pairs = (1..8).map { |i| parked(Accounts, "/users/u#{i}?tag=t#{i}", "many#{i}") }
results = pairs.reverse.map { |pair| finish(pair) }.reverse
check "eight overlapping requests", results.map { |r| r.body },
      (1..8).map { |i| "user u#{i} path=/users/u#{i} q=t#{i} session=u#{i}" }

# 6. Observer stayed balanced across all overlapping requests.
check "observer balanced under overlap", OBS.summary, "requests=16 orphans=0 open=0 phases_positive=true"
Accounts.observer = nil

# 7. Concurrent SQLiteSessions (per-thread Spinoff connections).
spairs = (1..4).map { |i| parked(SqliteSite, "/login/s#{i}", "sql#{i}") }
sresults = spairs.reverse.map { |pair| finish(pair) }.reverse
check "sqlite sessions login overlap", sresults.map { |r| r.body },
      (1..4).map { |i| "logged=s#{i} account=s#{i}" }
scookies = sresults.map { |r| r.cookie_named("srv.session").split(";")[0] }
sreads = scookies.map { |c| Thread.new { hit(SqliteSite, "/whoami", c) } }.map(&:value)
check "sqlite sessions read overlap", sreads.map { |r| r.body },
      (1..4).map { |i| "who=s#{i} account=s#{i}" }
SQLITE_STORE.close

# 7b. Road::SQLitePool hands each thread its own Road::SQLite connection.
POOL_PATH = "#{SQLITE_PATH}.pool"
[POOL_PATH, "#{POOL_PATH}-wal", "#{POOL_PATH}-shm"].each { |f| File.delete(f) if File.exist?(f) }
DB_POOL = Road::SQLitePool.new(POOL_PATH) do |db|
  db.exec("PRAGMA journal_mode=WAL")
  db.exec("PRAGMA busy_timeout=5000")
end
DB_POOL.connection.exec("CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT NOT NULL)")
connected = Queue.new
go = Queue.new
pool_threads = (1..4).map do |i|
  Thread.new do
    db = DB_POOL.connection
    connected << i
    go.pop # all four are alive together: the pool drops a finished thread's connection
    st = db.prepare("INSERT INTO kv (k, v) VALUES (?, ?)")
    st.bind_text(1, "k#{i}").bind_text(2, "v#{i}")
    st.step
    st.close
    rd = db.prepare("SELECT v FROM kv WHERE k = ?")
    rd.bind_text(1, "k#{i}")
    val = rd.step ? rd.text(0) : ""
    rd.close
    val
  end
end
4.times { connected.pop }
4.times { go << true }
pool_results = pool_threads.map(&:value)
check "sqlite pool concurrent queries", pool_results, %w[v1 v2 v3 v4]
check "sqlite pool per-thread connections", DB_POOL.size, 5
DB_POOL.close
check "sqlite pool closed", DB_POOL.size, 0

# 7c. Road::Semaphore enforces concurrency limits across native threads (used by Argon2id).
SEM = Road::Semaphore.new(2)
SEM_LOCK = Mutex.new
sem_active = [0]
sem_peak = [0]
sem_threads = (1..6).map do
  Thread.new do
    SEM.acquire do
      SEM_LOCK.synchronize do
        sem_active[0] += 1
        sem_peak[0] = sem_active[0] if sem_active[0] > sem_peak[0]
      end
      sleep 0.04
      SEM_LOCK.synchronize { sem_active[0] -= 1 }
    end
    true
  end
end
sem_done = sem_threads.map(&:value)
check "semaphore bounds concurrent threads", [sem_done.all?, sem_peak[0] <= 2 && sem_peak[0] >= 1], [true, true]

# 8. Later request on main thread sees nothing left over.
later = hit(Accounts, "/users/zed")
check "later request: body", later.body, "user zed path=/users/zed q= session=zed"
check "later request: headers", [later.headers["x-user"], later.headers["x-inner"]], ["zed", nil]
check "not dispatching on main thread", Road.dispatching?, false

puts $failures.zero? ? "native isolation: all checks passed" : "native isolation: #{$failures} failed"
exit($failures.zero? ? 0 : 1)
