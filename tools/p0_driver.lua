-- P1 process driver: request plus reply, 8-client fan-out and a 3 MiB reply, through a host's socket.
--   ymir-server script tools/p0_driver.lua HOST_BIN FAKE_BIN
-- HOST_BIN is the server under test; FAKE_BIN runs `fake-provider`.
local bin, fakebin = arg[1], arg[2]
assert(bin and fakebin and not arg[3],
  "usage: ymir-server script tools/p0_driver.lua HOST_BIN FAKE_BIN")
local function absolute(exe)
  if exe:sub(1, 1) == "/" then return exe end
  return path.join(fs.cwd(), exe)
end
bin, fakebin = absolute(bin), absolute(fakebin)

local N = 2000
local harness = assert(safe_root.harness())
local root = assert(safe_root.new())
local home = path.join(root, "h")
local tmp = path.join(root, "t")
local state = path.join(root, "state")
local project = path.join(root, "p")

local function guard(repo, ...)
  assert(safe_root.check(root, repo, project, home, tmp, state, ...))
end

local function clean(...)
  local argv = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM=1",
    "HOME=" .. home, "TMPDIR=" .. tmp, "YMIR_STATE_DIR=" .. state,
    "YMIR_PROC_HARNESS=" .. harness }
  for _, word in ipairs({ ... }) do argv[#argv + 1] = word end
  return argv
end

guard(nil)
for _, dir in ipairs({ home, tmp, state, project }) do assert(fs.mkdir(dir)) end
guard(nil)
local init = proc.run(clean("/usr/bin/git", "init", "-q", "--template="),
  { cwd = project, timeout = 15 })
assert(init.ok, "git init: " .. tostring(init.error) .. " " .. tostring(init.stderr))

local function fake_start(args)
  local argv = clean(fakebin, "fake-provider")
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  guard(project)
  local f = assert(proc.spawn(argv, { cwd = project }))
  local line = f:read_line(10000)
  local url = line and line:match("^listening on (http://127%.0%.0%.1:%d+/v1)$")
  return f, assert(url, "unexpected fake provider address: " .. tostring(line))
end

local function host_start(url, name)
  local listen = path.join(root, name)
  local zig_socket = path.join(listen, "server.sock")
  guard(project, listen, zig_socket)
  local h = assert(proc.spawn(clean("YMIR_PROVIDER_FAKE_URL=" .. url,
    "YMIR_PROVIDER_FAKE_MODELS=m", "YMIR_MODEL=fake/m",
    bin, "--host", "--listen", "unix:" .. listen, "--project", project, "--state", state),
    { cwd = project }))
  local ready
  repeat ready = h:read_line(10000) until ready == nil or ready:find("^ready unix:")
  local socket = ready and ready:match("^ready unix:(%S+)$")
  assert(socket == listen or socket == zig_socket, "unexpected host socket: " .. tostring(ready))
  return h, socket
end

local function connect(socket)
  guard(project, socket)
  local c = { conn = assert(sock.connect(socket)), id = 0 }
  function c:call(method, params)
    self.id = self.id + 1
    assert(self.conn:send(json.encode({ jsonrpc = "2.0", id = self.id, method = method, params = params or {} })))
    local want = '"id":' .. self.id .. ','
    while true do
      local line = assert(self.conn:recv(60000))
      if line:find(want, 1, true) and not line:find('"method":"event"', 1, true) then
        local m = json.decode(line)
        assert(m.result, method .. ": " .. line:sub(1, 300))
        return m.result, #line
      end
    end
  end
  -- Raw request and reply: no decode, for the per-op timing.
  function c:raw(line_fn)
    self.id = self.id + 1
    assert(self.conn:send(line_fn(self.id)))
    local want = '"id":' .. self.id .. ','
    while true do
      local line = assert(self.conn:recv(60000))
      if line:find(want, 1, true) and line:find('"result"', 1, true) then return #line end
    end
  end
  function c:until_completed(session)
    local n = 0
    while true do
      local line = assert(self.conn:recv(120000))
      if line:find('"method":"event"', 1, true) then n = n + 1 end
      if line:find('"turn.completed"', 1, true) then return n end
    end
  end
  local r = c:call("initialize", { protocol_version = 1, client_info = { name = "p1_driver", version = "0" } })
  c.pid = r.server_info and r.server_info.pid
  assert(c.conn:send(json.encode({ jsonrpc = "2.0", method = "initialized", params = {} })))
  return c
end
local function session_of(r) local s = r.session; if type(s) == "table" then s = s.id end; return s end
local function cpu_ms(pid)
  local r = proc.run({ "/bin/ps", "-o", "cputime=", "-p", tostring(pid) })
  local m, s = r.stdout:match("(%d+):([%d.]+)")
  return (tonumber(m) * 60 + tonumber(s)) * 1000
end
local function pct(t, p) table.sort(t); return t[math.max(1, math.ceil(#t * p))] end
local out = {}
local function emit(name, value, unit, extra) out[#out + 1] = string.format("%-34s %12.3f %s %s", name, value, unit, extra or "") end

-- A 1 KiB text, 3,072 deltas: an item of 3 MiB.
local chunk = string.rep("abcdefghijklmnop", 64)
local fake, url = fake_start({ "--deltas", "20000", "--text", "t " })
local host, socket = host_start(url, "s1")
local c = connect(socket)
local session = session_of(c:call("session/create", { root = project }))
c:call("session/subscribe", { session = session, after_seq = 0 })

-- request plus reply: session/stats (runner) and participants/list (host), N each after warmups.
local function loop(method)
  local tpl = '{"jsonrpc":"2.0","id":%d,"method":"' .. method .. '","params":{"session":"' .. session .. '"}}'
  for _ = 1, 200 do c:raw(function(id) return string.format(tpl, id) end) end
  local samples = {}
  local t0 = time.clock()
  for i = 1, N do
    local s = time.clock()
    c:raw(function(id) return string.format(tpl, id) end)
    samples[i] = (time.clock() - s) * 1e6
  end
  local total = (time.clock() - t0) * 1e6 / N
  emit("request_reply_" .. method:gsub("/", "_"), pct(samples, 0.5), "us/op p50", string.format("p95 %.1f mean %.1f n %d", pct(samples, 0.95), total, N))
end
loop("participants/list")
loop("session/stats")

-- fan-out: 8 more clients subscribe; one turn streams 20,000 deltas; host CPU per delivered event.
local clients = {}
for i = 1, 8 do clients[i] = connect(socket); clients[i]:call("session/subscribe", { session = session }) end
local cpu0 = cpu_ms(c.pid)
local t0 = time.clock()
c:call("turn/start", { session = session, input = { text = "stream" } })
local events = 0
for i = 1, 8 do events = events + clients[i]:until_completed(session) end
local wall = (time.clock() - t0) * 1000
c:until_completed(session)
local cpu1 = cpu_ms(c.pid)
emit("fanout_8_events_delivered", events, "events", string.format("wall %.1f ms", wall))
emit("fanout_8_host_cpu_per_event", (cpu1 - cpu0) * 1000 / events, "us host CPU per delivered event", string.format("host cpu %.0f ms (ps cputime, 10 ms steps)", cpu1 - cpu0))
for i = 1, 8 do clients[i]:call("session/unsubscribe", { session = session }); clients[i].conn:close() end
host:kill(); host:wait(5000); fake:kill()

-- 3 MiB request and reply: a 3 MiB session setting written, then read back (both through the runner).
local fake2, url2 = fake_start({ "--text", "ok" })
host, socket = host_start(url2, "s2")
c = connect(socket)
local s2 = session_of(c:call("session/create", { root = project }))
-- 960 KiB, not 3 MiB: a script string has a 1 MiB limit.
local value = string.rep(chunk, 960)
local okw, werr = pcall(c.call, c, "settings/write", { session = s2, scope = "session", key = "p0_big", value = value })
if not okw then
  emit("big_request_reply", 0, "skipped", tostring(werr):sub(1, 200))
else
  local wr, rd, bytes = {}, {}, 0
  for i = 1, 23 do
    local s = time.clock()
    c:call("settings/write", { session = s2, scope = "session", key = "p0_big", value = value })
    local w = (time.clock() - s) * 1e6
    s = time.clock()
    local _, n = c:call("settings/read", { session = s2, scope = "session", keys = { "p0_big" } })
    local r = (time.clock() - s) * 1e6
    if i > 3 then wr[#wr + 1] = w; rd[#rd + 1] = r end
    bytes = n
  end
  emit("big_request_settings_write", pct(wr, 0.5), "us p50", string.format("p95 %.0f request %d bytes n %d", pct(wr, 0.95), #value, #wr))
  emit("big_reply_settings_read", pct(rd, 0.5), "us p50", string.format("p95 %.0f reply %d bytes n %d", pct(rd, 0.95), bytes, #rd))
end
host:kill(); host:wait(5000); fake2:kill()
for _, l in ipairs(out) do print(l) end
assert(safe_root.check(root, nil))
fs.remove_tree(root)
