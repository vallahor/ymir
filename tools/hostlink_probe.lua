-- The host link probe: real turns of the native agent through the session host, as a wire client sees them.
--
--   ymir-server script tools/hostlink_probe.lua BIN [CASE...]
--
-- BIN is the ymir-server binary under test. Each case starts `BIN fake-provider`, then a host with a private HOME
-- and `--state` root under /tmp, connects to its socket and drives sessions with the wire methods. Nothing of the
-- user's ~/.ymir is read or written. Cases: turn stop reopen approve orphan workers pin policy restart cleanup
-- consult parentstart startpolicy oracle helpers (default: all). The other probe
-- cases need more workers (parallel), the Claude backend (claude) or the tool runtime and a client UI (parity,
-- fallback, sidebar, endtrash, btw, fork, two, codemode, engine, order, stream); the script prints them as
-- skipped. Prints `ok CASE` or `FAIL CASE: why`; exit 0 when every case passed, 1 when one failed, 2 on a usage error.

local bin = arg[1]
if not bin then
  io.stderr:write("usage: ymir-server script tools/hostlink_probe.lua BIN [CASE...]\n")
  os.exit(2)
end
if not (bin:sub(1, 1) == "/" or bin:find("^%a:")) then bin = path.join(fs.cwd(), bin) end
if path.sep == "\\" then
  print("skip all: the host does not run on Windows yet")
  os.exit(0)
end

local CASES = { "turn", "stop", "reopen", "approve", "orphan", "workers", "pin", "policy", "restart", "cleanup", "consult",
  "parentstart", "startpolicy", "oracle", "helpers", "group_cancel", "group_stop", "group_restart" }
local SKIPPED = {
  parallel = "needs workers (P7)",
  claude = "needs the Claude backend (P8)", parity = "needs the tool runtime and a client", fallback = "needs a client",
  sidebar = "needs a client", endtrash = "needs a client", btw = "needs a client", fork = "needs a client",
  two = "needs a client", codemode = "needs the tool runtime",
  engine = "needs the tool runtime", order = "needs the tool runtime", stream = "needs the tool runtime",
}
local WAIT_MS = 20000
local LINES_MAX = 100000

local wanted = {}
for i = 2, #arg do wanted[arg[i]] = true end
local function want(name)
  return next(wanted) == nil or wanted[name]
end

local base = assert(safe_root.new())
local failed = 0

local handles = {}
local function owned_spawn(argv, cwd)
  local handle = assert(proc.spawn(argv, { cwd = cwd }))
  handles[#handles + 1] = handle
  return handle
end

local function fixture_paths(home)
  return path.join(home, "proj"), path.join(home, "state"), path.join(home, "tmp"),
    path.join(home, "s")
end

local function guard(home, ...)
  local project, state, tmp, listen = fixture_paths(home)
  local socket = path.join(listen, "server.sock")
  assert(safe_root.check(home, project, project, state, tmp, listen, socket, ...))
  return project, listen, socket
end

local function clean(home, pid)
  local _, state, tmp = fixture_paths(home)
  return { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM=1",
    "YMIR_PROC_HARNESS=" .. (pid or assert(safe_root.harness())),
    "HOME=" .. home, "YMIR_STATE_DIR=" .. state, "TMPDIR=" .. tmp }
end

local function append(argv, ...)
  for _, word in ipairs({ ... }) do argv[#argv + 1] = word end
  return argv
end

-- A fake provider with these arguments; its URL.
local function fake_start(home, args)
  local project = guard(home)
  local argv = append(clean(home), bin, "fake-provider")
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local fake = owned_spawn(argv, project)
  local line = fake:read_line(10000)
  local url = line and line:match("^listening on (http://127%.0%.0%.1:%d+/v1)$")
  assert(url, "the fake provider did not start: " .. tostring(line) .. " " .. fake:stderr())
  return fake, url
end

-- A host on a fresh HOME and state root of the case, with the fake provider as the model. `extra`: more
-- environment for the host (nil: none).
-- `exe`: the host binary (nil: BIN).
local function host_start(home, url, extra, exe)
  local project, listen, expected_socket
  if exe then project, listen, expected_socket = guard(home, exe)
  else project, listen, expected_socket = guard(home) end
  local pid = extra and assert(extra.YMIR_PROC_HARNESS)
  if pid then assert(pid:match("^%d+$"), "invalid harness PID") end
  local argv = append(clean(home, pid), "YMIR_PROVIDER_FAKE_URL=" .. url,
    "YMIR_PROVIDER_FAKE_MODELS=m", "YMIR_MODEL=fake/m", "YMIR_TOOLS=all")
  local host = owned_spawn(append(argv, exe or bin, "--host", "--listen",
    "unix:" .. listen, "--state", path.join(home, "state")), project)
  local ready = host:read_line(10000)
  local socket = ready and ready:match("^ready unix:(%S+)$")
  assert(socket == expected_socket, "the host did not start: " .. tostring(ready)
    .. " " .. host:stderr())
  return host, socket
end

-- A wire client: requests with ids, the events and the server's requests kept in order.
-- `capabilities`: the initialize capabilities (nil: none).
local function connect(home, socket, capabilities)
  local _, _, expected_socket = guard(home)
  assert(socket == expected_socket, "unexpected host socket")
  local c = { conn = assert(sock.connect(socket)), id = 0, events = {}, requests = {} }
  function c:take(line)
    local m = json.decode(line)
    if m.method == "event" then self.events[#self.events + 1] = m.params
    elseif m.method and m.id ~= nil then self.requests[#self.requests + 1] = m end
    return m
  end
  function c:call(method, params)
    self.id = self.id + 1
    assert(self.conn:send(json.encode({ jsonrpc = "2.0", id = self.id, method = method, params = params or {} })))
    for _ = 1, LINES_MAX do
      local line, why = self.conn:recv(WAIT_MS)
      assert(line, method .. ": " .. tostring(why))
      local m = self:take(line)
      if m.id == self.id then
        assert(m.result, method .. ": " .. json.encode(m.error or m))
        return m.result
      end
    end
    error(method .. ": no reply")
  end
  function c:notify(method, params)
    assert(self.conn:send(json.encode({ jsonrpc = "2.0", method = method, params = params or {} })))
  end
  -- Waits for an event that `match` accepts; the event.
  function c:wait(match, ms)
    for _, e in ipairs(self.events) do if match(e) then return e end end
    local deadline = time.now() + (ms or WAIT_MS) / 1000
    for _ = 1, LINES_MAX do
      local left = math.floor((deadline - time.now()) * 1000)
      if left <= 0 then break end
      local line = self.conn:recv(left)
      if not line then break end
      local m = self:take(line)
      if m.method == "event" and match(m.params) then return m.params end
    end
    return nil
  end
  function c:text()
    local parts = {}
    for _, e in ipairs(self.events) do parts[#parts + 1] = json.encode(e) end
    return table.concat(parts, "\n")
  end
  c:call("initialize", { protocol_version = 1, client_info = { name = "hostlink_probe", version = "0" },
    capabilities = capabilities })
  c:notify("initialized")
  return c
end

-- The id of a session/create reply: `session` as the id, or as an object with `id`.
local function session_of(result)
  local s = result.session
  if type(s) == "table" then s = s.id end
  assert(type(s) == "string", "session/create: " .. json.encode(result))
  return s
end

local function completed(c, session, status)
  return c:wait(function(e)
    return e.session == session and e.type == "turn.completed" and (not status or e.data.status == status)
  end)
end

local function sqlite_run(project, db, sql, readonly)
  local home = path.dir(project)
  guard(home, db)
  local argv = append(clean(home), "/usr/bin/sqlite3", "-batch", "-init", "/dev/null",
    "-cmd", ".timeout 5000")
  if readonly then append(argv, "-readonly") end
  return proc.run(append(argv, db, sql), { cwd = project, timeout = 10 })
end

-- The dump of a worker session, empty when the case has no matching database.
local function session_dump(project, run)
  local state = path.join(project, ".ymir")
  assert(safe_root.check(path.dir(project), project, state))
  local found = proc.run({ "/usr/bin/find", state, "-path", "*" .. run .. "*",
    "-name", "session.db" }, { cwd = project })
  local db = found.ok and found.stdout:match("^[^\n]+")
  if not db then return "" end
  return sqlite_run(project, db, ".dump", true).stdout or ""
end

-- One case: a fresh HOME with a git project; `body(home, project)` returns nil or the reason it failed.
local function run_case(name, body)
  local home = path.join(base, name)
  local project, state, tmp, socket = fixture_paths(home)
  assert(safe_root.check(base, nil, home))
  assert(safe_root.check(home, nil, project, state, tmp, socket))
  for _, dir in ipairs({ project, state, tmp }) do assert(fs.mkdir(dir)) end
  local init = proc.run(append(clean(home), "/usr/bin/git", "init", "-q", "--template="),
    { cwd = project, timeout = 10 })
  assert(init.ok, init.stderr)
  local ok, why = pcall(body, home, project)
  for i = #handles, 1, -1 do handles[i]:kill() end
  handles = {}
  if ok and why == nil then
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. ": " .. tostring(why))
  end
end

-- turn: a prompt; the answer streams back from the host's runner, and the session names its model.
local function case_turn(home, project)
  local fake, url = fake_start(home, { "--text", "PONG" })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  c:call("session/subscribe", { session = session, after_seq = 0 })
  local started = time.now()
  c:call("turn/start", { session = session, input = { text = "say PONG" } })
  local done = completed(c, session)
  local ms = (time.now() - started) * 1000
  local read = c:call("session/read", { session = session })
  local stats = c:call("session/stats", { session = session })
  c.conn:close()
  host:kill()
  fake:kill()
  if not done then return "no turn.completed" end
  if done.data.status ~= "completed" then return "turn " .. tostring(done.data.status) end
  if not c:text():find("PONG", 1, true) then return "no PONG in the events" end
  if not json.encode(read.settings):find("fake/m", 1, true) then return "session/read has no model: " .. json.encode(read.settings) end
  if stats.context_window ~= 200000 then return "context_window " .. tostring(stats.context_window) end
  print(("turn: prompt to completion %.1f ms through the host"):format(ms))
end

-- stop: a slow stream (200 ms between deltas); turn/interrupt ends it before the text is all in.
local function case_stop(home, project)
  local fake, url = fake_start(home, { "--deltas", "100", "--delay", "200", "--text", "tok " })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  c:call("session/subscribe", { session = session, after_seq = 0 })
  c:call("turn/start", { session = session, input = { text = "talk long" } })
  local delta = c:wait(function(e) return e.type == "item.delta" and tostring(e.data.text):find("tok", 1, true) end)
  if delta then c:call("turn/interrupt", { session = session }) end
  local done = completed(c, session)
  local _, count = c:text():gsub("tok ", "")
  c.conn:close()
  host:kill()
  fake:kill()
  if not delta then return "no delta" end
  if not done then return "no turn.completed" end
  if done.data.status ~= "interrupted" then return "turn " .. tostring(done.data.status) end
  if count >= 100 then return "the whole text came in: " .. count end
end

-- reopen: host 1 makes a session; host 2 replays it and runs the next turn in the same session.
local function case_reopen(home, project)
  local fake, url = fake_start(home, { "--text", "PONG" })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  c:call("session/subscribe", { session = session, after_seq = 0 })
  c:call("turn/start", { session = session, input = { text = "first prompt alpha" } })
  local first = completed(c, session, "completed")
  c.conn:close()
  host:kill()
  host:wait(5000)
  if not first then fake:kill() return "the first turn did not complete" end
  host, socket = host_start(home, url)
  c = connect(home, socket)
  -- A new host knows the project once a request names its root.
  c:call("session/subscribe", { session = session, after_seq = 0, root = project })
  local replayed = c:wait(function(e) return json.encode(e):find("first prompt alpha", 1, true) ~= nil end)
  c:call("turn/start", { session = session, input = { text = "second prompt beta" } })
  local second = c:wait(function(e)
    return e.session == session and e.type == "turn.completed" and e.seq and e.seq > first.seq
  end)
  c.conn:close()
  host:kill()
  fake:kill()
  if not replayed then return "the replay has no first prompt" end
  if not second then return "no second turn.completed" end
  if second.data.status ~= "completed" then return "second turn " .. tostring(second.data.status) end
end

-- approve: `/ymir-mode ask` sets the session mode; the model's bash call opens a request; the client's answer
-- (once) resolves it and the turn ends with the model's text. No tool runtime yet (P6): the call itself does not run.
local function case_approve(home, project)
  local fake, url = fake_start(home, { "--tool", "echo approved > probe.txt", "--text", "DONE" })
  local host, socket = host_start(home, url)
  local c = connect(home, socket, { requests = { "approval", "dialog" } })
  local session = session_of(c:call("session/create", { root = project }))
  c:call("session/subscribe", { session = session, after_seq = 0 })
  local mode = c:call("turn/start", { session = session, input = { text = "/ymir-mode ask" } })
  local set = c:wait(function(e) return e.type == "settings.updated" and e.data.key == "mode" end)
  c:call("turn/start", { session = session, input = { text = "make the file" } })
  local opened = c:wait(function(e) return e.session == session and e.type == "request.opened" end)
  for _ = 1, LINES_MAX do
    if #c.requests > 0 then break end
    local line = c.conn:recv(WAIT_MS)
    if not line then break end
    c:take(line)
  end
  local asked = c.requests[1]
  if asked then
    assert(c.conn:send(json.encode({ jsonrpc = "2.0", id = asked.id, result = { decision = "once" } })))
  end
  local resolved = c:wait(function(e) return e.type == "request.resolved" end)
  local done = completed(c, session)
  c.conn:close()
  host:kill()
  fake:kill()
  if mode.item ~= "" then return "/ymir-mode started a turn: " .. json.encode(mode) end
  if not set or set.data.value ~= "ask" then return "no settings.updated of mode ask" end
  if not opened then return "no request.opened" end
  if opened.data.title ~= "Allow bash?" then return "request title " .. tostring(opened.data.title) end
  if opened.data.message ~= "echo approved > probe.txt" or opened.data.reason ~= opened.data.message then
    return "request message " .. tostring(opened.data.message) .. ", reason " .. tostring(opened.data.reason)
  end
  if not asked or asked.method ~= "request/approval" then return "no request/approval" end
  if not resolved or resolved.data.decision ~= "once" then return "the request did not resolve once" end
  if not done then return "no turn.completed" end
  if done.data.status ~= "completed" then return "turn " .. tostring(done.data.status) end
  if not c:text():find("DONE", 1, true) then return "no DONE in the events" end
end

-- The rows of `sql` in project.db of `project` (nil while it does not exist).
local function project_rows(project, sql)
  local rows = sqlite.read(path.join(project, ".ymir", "local", "project.db"), sql)
  return rows
end

-- workers: workers/start admits a run of the session at once; the host starts its runner (`--run --worker`) off
-- the request path, the runner's turn gets the fake provider's text, and the session gets the end notice as mail.
local function case_workers(home, project)
  local fake, url = fake_start(home, { "--text", "WORKED" })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local started = time.now()
  local run = c:call("workers/start", { session = session, task = "say WORKED" }).session
  local reply_ms = (time.now() - started) * 1000
  local state, data, mail
  local deadline = time.now() + WAIT_MS / 1000
  while time.now() < deadline do
    local rows = project_rows(project, ("SELECT state, data FROM run WHERE id = '%s'"):format(run))
    state = rows and rows[1] and rows[1][1]
    data = rows and rows[1] and rows[1][2]
    -- A run that a session started tells the session (`sup:<session>`).
    local mails = project_rows(project, ("SELECT text FROM mail WHERE recipient = 'sup:%s'"):format(session))
    mail = mails and mails[1] and mails[1][1]
    if mail then break end
    time.sleep(0.05)
  end
  c.conn:close()
  host:kill()
  fake:kill()
  if type(run) ~= "string" or not run:find("^yw_") then return "workers/start: no run id: " .. tostring(run) end
  if state ~= "done" then return "the run is " .. tostring(state) .. ", not done: " .. tostring(data) end
  if not mail then return "no end notice to sup:" .. session .. "; the run: " .. tostring(data) end
  if not mail:find("[ymir_worker completed]", 1, true) or not mail:find("WORKED", 1, true) then
    return "end notice: " .. mail
  end
  print(("workers: workers/start reply %.1f ms; the worker's turn and its end notice through the host"):format(reply_ms))
end

-- The state and the result of run `run` once it ended (nil, nil after WAIT_MS).
local function run_end(project, run)
  local deadline = time.now() + WAIT_MS / 1000
  while time.now() < deadline do
    local rows = project_rows(project, ("SELECT state, data FROM run WHERE id = '%s'"):format(run))
    local state = rows and rows[1] and rows[1][1]
    if state == "done" or state == "failed" or state == "cancelled" then return state, rows[1][2] end
    time.sleep(0.05)
  end
end

-- pin: the host runs from a copy of BIN. Its first worker pins the binary in the project's .ymir/local/bin/<build
-- id>/; the copy is then removed, and the next worker still starts, from the pin.
local function case_pin(home, project)
  local exe = path.join(home, "ymir-server")
  guard(home, exe)
  local copied = proc.run({ "/bin/cp", bin, exe }, { cwd = project })
  if not copied.ok then return "cp: " .. tostring(copied.error) end
  local fake, url = fake_start(home, { "--text", "PINNED" })
  local host, socket = host_start(home, url, nil, exe)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local first = c:call("workers/start", { session = session, task = "one" }).session
  local first_state, first_data = run_end(project, first)
  local pins = {}
  local bin_dir = path.join(project, ".ymir", "local", "bin")
  for _, id in ipairs(fs.list(bin_dir) or {}) do
    if fs.exists(path.join(bin_dir, id, "ymir-server")) then pins[#pins + 1] = id end
  end
  fs.remove_tree(exe)
  local second = c:call("workers/start", { session = session, task = "two" }).session
  local second_state, second_data = run_end(project, second)
  c.conn:close()
  host:kill()
  fake:kill()
  if first_state ~= "done" then return "the first run is " .. tostring(first_state) .. ": " .. tostring(first_data) end
  if #pins ~= 1 then return "pins in " .. bin_dir .. ": " .. #pins end
  if second_state ~= "done" then
    return "the run after the binary was removed is " .. tostring(second_state) .. ": " .. tostring(second_data)
  end
end

-- policy: a worker whose run has a policy refuses what the policy denies. The fake model asks each worker for
-- `rm -f victim.txt`. A worker from workers/start (no policy) removes the file. A start request row whose run has
-- the policy `deny exec rm *` (as a parent's start{policy=...} writes it; the sqlite3 command line writes it here)
-- gets a worker that keeps the file.
local function case_policy(home, project)
  local victim = path.join(project, "victim.txt")
  assert(fs.write(victim, "keep"))
  local fake, url = fake_start(home, { "--tool", "rm -f victim.txt", "--text", "DONE" })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local open = c:call("workers/start", { session = session, task = "remove the file" }).session
  local open_state, open_data = run_end(project, open)
  local removed = not fs.exists(victim)
  assert(fs.write(victim, "keep"))
  local run = "yw_00000000000000a1"
  local request = json.encode({ kind = "start", run = { id = run, parent = "sup:" .. session, name = "guarded",
    task = "remove the file", cwd = project, policy = json.encode({ rules = { { deny = "exec rm *" } } }) } })
  local sql = ("INSERT INTO mail (at, sender, recipient, text, call, kind, priority)" ..
    " VALUES (%d, 'sup:%s', 'host', '%s', 1, 'call', 'interrupt')")
    :format(math.floor(time.now() * 1000), session, request:gsub("'", "''"))
  local db = path.join(project, ".ymir", "local", "project.db")
  local inserted = sqlite_run(project, db, sql, false)
  local state, data
  if inserted.ok then state, data = run_end(project, run) end
  local kept = fs.exists(victim)
  local dumped = session_dump(project, run)
  c.conn:close()
  host:kill()
  fake:kill()
  if open_state ~= "done" then return "the run without a policy is " .. tostring(open_state) .. ": " .. tostring(open_data) end
  if not removed then return "the run without a policy did not remove the file" end
  if not inserted.ok then return "sqlite3: " .. tostring(inserted.error) end
  if state ~= "done" then return "the run with the policy is " .. tostring(state) .. ": " .. tostring(data) end
  if not kept then return "the run with the policy removed the file" end
  if not dumped:find([[Blocked by the worker policy rule \"deny exec rm *\"]], 1, true) then
    return "no policy refusal in the worker's session.db " .. tostring(found.stdout)
  end
  if not tostring(data):find("exec rm", 1, true) then return "the run's policy: " .. tostring(data) end
end

-- consult: a consultant run (agent consultant, security read-only, restart temporary, as consult{} writes its start
-- request) reads only: the fake model asks it for `rm -f victim.txt` and the file stays. Its last text is the run's
-- answer, and its end notice is read history: the caller has the answer as its tool result.
local function case_consult(home, project)
  local victim = path.join(project, "victim.txt")
  local fake, url = fake_start(home, { "--tool", "rm -f victim.txt", "--text", "ANSWERED" })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  -- A first worker opens the project's scheduler and project.db.
  run_end(project, c:call("workers/start", { session = session, task = "first" }).session)
  assert(fs.write(victim, "keep"))
  local run = "yw_00000000000000d1"
  local request = json.encode({ kind = "start", run = { id = run, parent = "sup:" .. session, task = "remove the file",
    cwd = project, agent = "consultant", security = "read-only", restart = "temporary" } })
  local sql = ("INSERT INTO mail (at, sender, recipient, text, call, kind, priority)" ..
    " VALUES (%d, 'sup:%s', 'host', '%s', 1, 'call', 'interrupt')")
    :format(math.floor(time.now() * 1000), session, request:gsub("'", "''"))
  local db = path.join(project, ".ymir", "local", "project.db")
  local inserted = sqlite_run(project, db, sql, false)
  local state, data
  if inserted.ok then state, data = run_end(project, run) end
  local kept = fs.exists(victim)
  local answer = project_rows(project, ("SELECT answer FROM run WHERE id = '%s'"):format(run))
  local notice = project_rows(project, ("SELECT read FROM mail WHERE recipient = 'sup:%s' AND sender = 'ymir' AND text LIKE '%%%s%%'")
    :format(session, run))
  c.conn:close()
  host:kill()
  fake:kill()
  if not inserted.ok then return "sqlite3: " .. tostring(inserted.error) end
  if state ~= "done" then return "the consultant is " .. tostring(state) .. ": " .. tostring(data) end
  if not kept then return "the read-only consultant removed the file" end
  local text = answer and answer[1] and answer[1][1]
  if text ~= "ANSWERED" then return "the consultant's answer: " .. tostring(text) end
  local read = notice and notice[1] and notice[1][1]
  if tostring(read) ~= "1" then return "the consultant's end notice is not read history: " .. tostring(read) end
end

-- The codemode script of the fake model in the start cases. A run that a session started (its own row has
-- `parent=sup:`) calls tools.start`start`; its child runs `child`. So the child starts no grandchild.
local function parent_script(start, child)
  return ('local q = tools.query{from="runs"}\n' ..
    'if tostring(q):find("parent=sup:", 1, true) then return tools.start%s end\n%s'):format(start, child)
end

-- A fake provider whose first answer calls codemode with `script`, then says DONE.
local function fake_codemode(home, script)
  return fake_start(home, { "--tool", script, "--tool-name", "codemode",
    "--tool-arg", "code", "--text", "DONE" })
end

-- A real worker returns from the first foreground bash with a live service. Only then
-- can the second call publish its PID. Keep the worker in its provider turn at the stop.
local function group_end(home, project, stop_host, crash)
  local sibling = crash and [==[
      (trap '' TERM; echo ready > sibling.ready
       for ((i=0; i<600; i++)); do test -f group.release && exit; sleep .1; done
      ) </dev/null >/dev/null 2>&1 & echo $! > sibling.pid
      for ((i=0; i<100; i++)); do test -e sibling.ready && break; sleep .05; done
      test -e sibling.ready
  ]==] or ""
  local script = [==[
    tools.bash{command=[[
      (trap 'echo term > group.term; exit 0' TERM
       echo listening > group.listening
       for ((i=0; i<600; i++)); do
         if test -e group.release; then echo done > group.released; exit; fi; sleep .1
       done
      ) </dev/null >/dev/null 2>&1 & echo $! > group.pid
    ]==] .. sibling .. [==[
    ]]}
    tools.bash{command=[[
      for ((i=0; i<100; i++)); do test -e group.listening && break; sleep .05; done
      test -e group.listening && p=$(cat group.pid) && kill -0 "$p" && echo "$p" > group.ready
    ]]}
  ]==]
  local _, url = fake_start(home, { "--tool", script, "--tool-name", "codemode",
    "--tool-arg", "code", "--deltas", "300", "--delay", "200", "--text", "wait " })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local run = c:call("workers/start", { session = session, task = "start service" }).session
  assert(run and run:match("^yw_%w+$"), "worker did not start")
  local ready = path.join(project, "group.ready")
  local receipt = path.join(project, "group.term")
  local release = path.join(project, "group.release")
  guard(home, ready, receipt, release)
  local ok, why = pcall(function()
    local deadline = time.now() + WAIT_MS / 1000
    local pid
    repeat
      pid = (fs.read(ready) or ""):match("^(%d+)\n$")
      if not pid then time.sleep(0.05) end
    until pid or time.now() >= deadline
    assert(pid and tonumber(pid) > 1, "no live service after foreground return")
    local function running(target)
      local ps = proc.run(append(clean(home), "/bin/ps", "-o", "stat=", "-p", target or pid),
        { cwd = project, timeout = 2 })
      if ps.ok then return not (ps.stdout or ""):match("^%s*Z") end
      assert(ps.exit == 1, "could not inspect service: " .. tostring(ps.stderr))
      return false
    end
    assert(running() and not fs.exists(receipt), "service ended before the stop")
    local saved, ping, reply, other, younger
    if crash then
      younger = assert(fs.read(path.join(project, "sibling.pid"))):match("^(%d+)\n$")
      assert(younger and younger ~= pid and running(younger), "second service did not start")
      ping, reply = path.join(project, "other.ping"), path.join(project, "other.reply")
      guard(home, ping, reply)
      other = owned_spawn(append(clean(home), "/bin/sh", "-c",
        "echo ready; for i in $(seq 1 400); do " ..
        "if test -f other.ping; then echo pong >other.reply; exit; fi; sleep .05; done"), project)
      assert(other:read_line(5000) == "ready", "unrelated service did not start")
      local records = path.join(home, "s", "procs")
      guard(home, records)
      local owner
      for _, name in ipairs(assert(fs.list(records))) do
        local candidate = name:match("^o(%d+)%.%d+%-g%d+%.%d+$")
        if candidate then
          local file = path.join(records, name)
          guard(home, file)
          if (fs.read(file) or ""):match("^" .. pid .. "%.%d+\n$") then
            assert(not owner, "two owners claim the same service")
            owner, saved = candidate, file
          end
        end
      end
      assert(owner and saved, "no record for this service")
      local function signal(target, sig)
        assert(proc.run(append(clean(home), "/bin/kill", sig, tostring(target)),
          { cwd = project, timeout = 2 }).ok, "failed to signal the fixture")
      end
      -- The stopped host cannot reap its child or sweep the record before the restart.
      signal(host.pid, "-STOP")
      local identity = proc.run(append(clean(home), "/bin/ps", "-ww", "-p", owner,
        "-o", "ppid=", "-o", "command="), { cwd = project, timeout = 2 })
      local pins = path.join(project, ".ymir", "local", "bin")
      guard(home, pins)
      local names = assert(fs.list(pins))
      assert(#names == 1, "expected a single private worker pin")
      local exe = path.join(pins, names[1], "ymir-server")
      guard(home, exe)
      assert(proc.run(append(clean(home), "/usr/bin/cmp", "-s", bin, exe),
        { cwd = project, timeout = 5 }).ok, "worker pin differs from the tested binary")
      local args = exe .. " --run --worker --session " .. run .. " --cwd " .. project
      assert(identity.ok and tonumber(identity.stdout:match("^%s*(%d+)")) == host.pid
        and identity.stdout:find(args, 1, true),
        "record does not name this host's worker runner")
      signal(owner, "-KILL")
      signal(host.pid, "-KILL")
      host:wait(5000)
      assert(running() and fs.exists(saved), "service or record went before restart")
      host, socket = host_start(home, url)
    elseif stop_host then
      assert(proc.run(append(clean(home), "/bin/kill", "-TERM", tostring(host.pid)),
        { cwd = project, timeout = 2 }).ok, "could not stop the host")
      assert(host:wait(10000) == 0, "host did not exit cleanly")
    else
      c:call("workers/cancel", { session = run })
      assert(run_end(project, run) == "cancelled", "worker was not cancelled")
    end
    deadline = time.now() + 8
    while running() and time.now() < deadline do time.sleep(0.05) end
    assert(not running(), "service survived " .. (stop_host and "host stop" or "worker cancel"))
    assert(fs.read(receipt) == "term\n", "service did not receive TERM")
    if saved then
      while running(younger) and time.now() < deadline do time.sleep(0.05) end
      assert(not running(younger), "TERM-resistant sibling survived restart")
      while fs.exists(saved) and time.now() < deadline do time.sleep(0.05) end
      assert(not fs.exists(saved), "record left after confirmed exit")
      assert(fs.write(ping, "ping\n"))
      assert(other:wait(5000) == 0 and fs.read(reply) == "pong\n", "unrelated service was lost")
    end
  end)
  -- The baseline leaks this service. Release only this fixture's process, never a reused PID.
  assert(fs.write(release, "release\n"))
  if not ok then
    local deadline = time.now() + 2
    while not fs.exists(path.join(project, "group.released")) and time.now() < deadline do
      time.sleep(0.05)
    end
  end
  c.conn:close()
  assert(ok, why)
end

-- The first child run of `parent`: its id once its row exists (nil after WAIT_MS).
local function child_of(project, parent)
  local deadline = time.now() + WAIT_MS / 1000
  while time.now() < deadline do
    local rows = project_rows(project, ("SELECT id FROM run WHERE parent = '%s'"):format(parent))
    if rows and rows[1] then return rows[1][1] end
    time.sleep(0.05)
  end
end

-- The text of the first mail from ymir to `recipient` that names `run` (nil after WAIT_MS).
local function mail_about(project, recipient, run)
  local deadline = time.now() + WAIT_MS / 1000
  while time.now() < deadline do
    local rows = project_rows(project, ("SELECT text FROM mail WHERE recipient = '%s' AND sender = 'ymir' AND text LIKE '%%%s%%'")
      :format(recipient, run))
    if rows and rows[1] then return rows[1][1] end
    time.sleep(0.05)
  end
end


-- The tool results in a session.db dump, for a failure's reason.
local function tool_lines(dump)
  local lines = {}
  for line in dump:gmatch("[^\n]+") do
    if line:find("item.completed", 1, true) and line:find("tool_call", 1, true) and #lines < 4 then
      lines[#lines + 1] = line:sub(-600)
    end
  end
  return table.concat(lines, "\n")
end

-- parentstart: a parent start{}s a worker. A worker from workers/start (the parent runner) calls start{} in
-- codemode; the host starts the child with the worker as its parent, the child's turn ends done, and the
-- parent gets the child's end notice.
local function case_parentstart(home, project)
  local fake, url = fake_codemode(home,
    parent_script('{task="say DONE", name="kid"}', 'return "child"'))
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local parent = c:call("workers/start", { session = session, task = "start a child" }).session
  local parent_state, parent_data = run_end(project, parent)
  local child = child_of(project, parent)
  local state, data, notice
  if child then
    state, data = run_end(project, child)
    notice = mail_about(project, parent, child)
  end
  local parent_dump = session_dump(project, parent)
  c.conn:close()
  host:kill()
  fake:kill()
  if parent_state ~= "done" then return "the parent is " .. tostring(parent_state) .. ": " .. tostring(parent_data) end
  if not child then return "the parent started no child: " .. tool_lines(parent_dump) end
  if state ~= "done" then return "the child is " .. tostring(state) .. ": " .. tostring(data) end
  if not tostring(data):find('"name":"kid"', 1, true) then return "the child's row: " .. tostring(data) end
  if not notice or not notice:find("[ymir_worker completed]", 1, true) then
    return "the parent's end notice of the child: " .. tostring(notice)
  end
end

-- helpers: the coordination helpers run in a real runner. A worker from workers/start calls msg{} and me() in
-- codemode (helpers, not tools.*); the mail reaches its session and the result names the worker's own run.
local function case_helpers(home, project)
  local fake, url = fake_codemode(home,
    'local m = msg{text="HELPER MAIL"} return "sent " .. m.state .. " by " .. me().id')
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local run = c:call("workers/start", { session = session, task = "mail the session" }).session
  local state, data = run_end(project, run)
  local mails = project_rows(project, ("SELECT sender, text FROM mail WHERE recipient = 'sup:%s' AND text = 'HELPER MAIL'")
    :format(session))
  local dump = session_dump(project, run)
  c.conn:close()
  host:kill()
  fake:kill()
  if state ~= "done" then return "the run is " .. tostring(state) .. ": " .. tostring(data) end
  if not (mails and mails[1]) then return "no helper mail to sup:" .. session .. ": " .. tool_lines(dump) end
  if mails[1][1] ~= run then return "the mail's sender is " .. tostring(mails[1][1]) .. ", not " .. run end
  if not dump:find("by " .. run, 1, true) then return "the codemode result does not name the run: " .. tool_lines(dump) end
end

-- startpolicy: a start{policy=...} worker refuses. The parent runner start{}s a child with the policy
-- `deny exec rm *`; the fake model asks the child for `rm -f victim.txt` in codemode, and the file stays.
local function case_startpolicy(home, project)
  local victim = path.join(project, "victim.txt")
  assert(fs.write(victim, "keep"))
  local fake, url = fake_codemode(home, parent_script(
    '{task="remove the file", name="guarded", policy={rules={{deny="exec rm *"}}}}',
    'return tools.bash({command="rm -f victim.txt"}, {expect="any"})'))
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local parent = c:call("workers/start", { session = session, task = "start a guarded child" }).session
  local parent_state, parent_data = run_end(project, parent)
  local child = child_of(project, parent)
  local state, data
  if child then state, data = run_end(project, child) end
  local kept = fs.exists(victim)
  local parent_dump = session_dump(project, parent)
  local dump = child and session_dump(project, child) or ""
  c.conn:close()
  host:kill()
  fake:kill()
  if parent_state ~= "done" then return "the parent is " .. tostring(parent_state) .. ": " .. tostring(parent_data) end
  if not child then return "the parent started no child: " .. tool_lines(parent_dump) end
  if state ~= "done" then return "the child is " .. tostring(state) .. ": " .. tostring(data) end
  if not kept then return "the child with the policy removed the file" end
  if not tostring(data):find("exec rm", 1, true) then return "the child's policy: " .. tostring(data) end
  if not dump:find("deny exec rm *", 1, true) then return "no policy refusal in the child's session.db: " .. tool_lines(dump) end
end

-- restart: a waiting worker survives a host restart with no process, and mail wakes it in a new runner from its
-- session. The run sleeps on a message wait as a worker's wait{mail=true} leaves it (the sqlite3 command line writes
-- the row here); a new host keeps it sleeping; a mail row wakes it; the new runner's prompt says why and has the mail.
local function case_restart(home, project)
  local fake, url = fake_start(home, { "--text", "DONE" })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local run = c:call("workers/start", { session = session, task = "first turn" }).session
  local first = run_end(project, run)
  c.conn:close()
  host:kill()
  local db = path.join(project, ".ymir", "local", "project.db")
  local sleep_sql = ("UPDATE run SET state = 'sleeping', ended = 0, data = json_set(data, "
    .. "'$.state', 'sleeping', '$.wait_kind', 'message', '$.wait_arg', '', '$.ended_ms', 0) "
    .. "WHERE id = '%s'"):format(run)
  local slept = sqlite_run(project, db, sleep_sql, false)

  host, socket = host_start(home, url)
  c = connect(home, socket)
  session = session_of(c:call("session/create", { root = project }))
  time.sleep(1.2)
  local kept = project_rows(project, ("SELECT state FROM run WHERE id = '%s'"):format(run))
  local runners = proc.run({ "pgrep", "-f", "--session " .. run })
  local mailed = sqlite_run(project, db, ("INSERT INTO mail (at, sender, recipient, text, kind, priority)"
    .. " VALUES (%d, 'sup:%s', '%s', 'please go on', 'message', 'normal')"):format(math.floor(time.now() * 1000), session, run), false)
  local state, data = run_end(project, run)
  local dumped = session_dump(project, run)
  c.conn:close()
  host:kill()
  fake:kill()
  if first ~= "done" then return "the first turn is " .. tostring(first) end
  if not slept.ok then return "sqlite3 update: " .. tostring(slept.error) end
  if not (kept and kept[1] and kept[1][1] == "sleeping") then return "after the restart the run is " .. json.encode(kept) end
  if (runners.stdout or ""):find("%d") then return "a sleeping run has a runner process: " .. runners.stdout end
  if not mailed.ok then return "sqlite3 insert: " .. tostring(mailed.error) end
  if state ~= "done" then return "the woken run is " .. tostring(state) .. ": " .. tostring(data) end
  local out = dumped
  if not out:find("[ymir wake] a message came", 1, true) then return "no wake text in the run's session.db" end
  if not out:find("please go on", 1, true) then return "no mail in the woken runner's prompt" end
  if not out:find("first turn", 1, true) then return "the woken runner lost the first turn's session" end
end

-- cleanup: a worker in a worktree leaves a file there. When its run ends, the host checks the tree off the loop:
-- it holds work, so the cleanup waits with a why in the run's row and the tree stays. No mail goes to the parent. The work is then committed on the run's
-- branch (not merged), and the parent's approval (a cleanup request row; the sqlite3 command line writes it here)
-- removes the tree. The branch, not merged, stays. The repository's .ymir/worktree-include list brings an ignored local
-- file into the tree; a missing one is named in the worker's first prompt.
local function case_cleanup(home, project)
  local git = function(dir, ...)
    return proc.run(append(clean(home), "/usr/bin/git", "-C", dir,
      "-c", "user.email=t@t", "-c", "user.name=t", ...), { cwd = project })
  end
  assert(fs.write(path.join(project, "README"), "x"))
  assert(fs.write(path.join(project, ".gitignore"), "local.env\n.ymir/\n"))
  assert(fs.write(path.join(project, "local.env"), "KEY=1"))
  assert(fs.mkdir(path.join(project, ".ymir")))
  assert(fs.write(path.join(project, ".ymir", "worktree-include"), "local.env\nnope.txt\n"))
  git(project, "add", "README", ".gitignore")
  local base = git(project, "commit", "-qm", "init")
  local fake, url = fake_start(home, { "--tool", "echo work > made.txt", "--text", "DONE" })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local db = path.join(project, ".ymir", "local", "project.db")
  local insert = function(id, request)
    local sql = ("INSERT INTO mail (at, sender, recipient, text, call, kind, priority)" ..
      " VALUES (%d, 'sup:%s', 'host', '%s', 1, 'call', 'interrupt')")
      :format(math.floor(time.now() * 1000), session, json.encode(request):gsub("'", "''"))
    return sqlite_run(project, db, sql, false)
  end
  local run = "yw_00000000000000c1"
  -- Opens the project's workers (project.db) before the row goes in.
  c:call("workers/start", { session = session, task = "warm up" })
  local started = insert(run, { kind = "start", run = { id = run, parent = "sup:" .. session, task = "make a file",
    cwd = project, worktree = true } })
  local state, data = run_end(project, run)
  local tree = path.join(project, ".ymir", "local", "worktrees", run)
  local function cleanup_of()
    local rows = project_rows(project, ("SELECT json_extract(data, '$.cleanup'), json_extract(data, '$.cleanup_why')" ..
      " FROM run WHERE id = '%s'"):format(run))
    return rows and rows[1] and rows[1][1], rows and rows[1] and rows[1][2]
  end
  -- Any cleanup mail to the parent; the cleanup sends none.
  local function cleanup_mail()
    local mails = project_rows(project, ("SELECT text FROM mail WHERE recipient = 'sup:%s' AND text LIKE " ..
      "'[ymir cleanup]%%'"):format(session))
    return mails and mails[1] and mails[1][1]
  end
  -- The cleanup is first pending (the run ended), then waits once the tree check is done.
  local WAITS_WHY = "cleanup waits for approval: the worktree holds files"
  local waiting, waiting_why, why
  local deadline = time.now() + WAIT_MS / 1000
  while time.now() < deadline do
    waiting, waiting_why = cleanup_of()
    if waiting == "waiting" and waiting_why == WAITS_WHY then break end
    time.sleep(0.05)
  end
  local mailed = cleanup_mail()
  local kept = fs.exists(path.join(tree, "made.txt"))
  local copied = fs.exists(path.join(tree, "local.env"))
  local session_db = path.join(project, ".ymir", "local", "runs", run, "session.db")
  local dumped = sqlite_run(project, session_db, ".dump", true).stdout or ""
  git(tree, "add", "made.txt")
  local committed = git(tree, "commit", "-qm", "work")
  -- Check that the worker received the input, then remove its ignored copy before approval.
  if copied then
    local removed = proc.run(append(clean(home), "/bin/rm", "--", path.join(tree, "local.env")),
      { cwd = tree, timeout = 10 })
    assert(removed.ok, removed.stderr)
  end
  local approved = insert(run, { kind = "cleanup", id = run, how = "approve" })
  local done
  deadline = time.now() + WAIT_MS / 1000
  while time.now() < deadline do
    done, why = cleanup_of()
    if done == "done" then break end
    time.sleep(0.05)
  end
  local mailed_after = cleanup_mail()
  local gone = not fs.exists(tree)
  local branch = git(project, "rev-parse", "--verify", "-q", "ymir/" .. run)
  c.conn:close()
  host:kill()
  fake:kill()
  if not base.ok then return "git commit: " .. tostring(base.error) end
  if not started.ok then return "sqlite3: " .. tostring(started.error) end
  if state ~= "done" then return "the run is " .. tostring(state) .. ": " .. tostring(data) end
  if waiting ~= "waiting" then
    return "before the approval the cleanup is " .. tostring(waiting) .. ": " .. tostring(waiting_why)
  end
  if waiting_why ~= WAITS_WHY then
    return "the cleanup why: " .. tostring(waiting_why)
  end
  if mailed then return "a cleanup mail to the parent: " .. mailed end
  if not kept then return "the tree went before the approval" end
  if not copied then return "local.env was not copied into the tree" end
  if not dumped:find("skipped missing inputs: nope.txt", 1, true) then
    return "no copy notice in the worker's prompt"
  end
  if not committed.ok then return "git commit in the tree: " .. tostring(committed.error) end
  if not approved.ok then return "sqlite3: " .. tostring(approved.error) end
  if done ~= "done" then return "after the approval the cleanup is " .. tostring(done) .. ": " .. tostring(why) end
  if mailed_after then return "a cleanup mail to the parent: " .. mailed_after end
  if not gone then return "the tree is still there: " .. tree end
  if not branch.ok then return "the branch that is not merged went" end
end

-- The ymir-server processes (host and runners) whose command line names `state`.
local function processes_of(state)
  local r = proc.run({ "pgrep", "-f", state })
  local n = 0
  for _ in (r.stdout or ""):gmatch("%d+") do n = n + 1 end
  return n
end

-- orphan: the host runs with YMIR_PROC_HARNESS set to a stand-in harness, as a headless run starts it. When the
-- harness is gone, with no stop from the client, the host exits 0 and its runner ends with it: no ymir-server
-- process of the case's state root stays.
local function case_orphan(home, project)
  guard(home)
  local harness = owned_spawn(append(clean(home), "/bin/sleep", "60"), project)
  local fake, url = fake_start(home, { "--text", "PONG" })
  local host, socket = host_start(home, url, { YMIR_PROC_HARNESS = tostring(harness.pid) })
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  c:call("session/subscribe", { session = session, after_seq = 0 })
  c:call("turn/start", { session = session, input = { text = "ping" } })
  local done = completed(c, session)
  local state = path.join(home, "state")
  local before = processes_of(state)
  harness:kill()
  local code, why = host:wait(5000)
  local left = processes_of(state)
  for _ = 1, 30 do
    if left == 0 then break end
    time.sleep(0.1)
    left = processes_of(state)
  end
  c.conn:close()
  host:kill()
  fake:kill()
  if not done then return "no turn.completed" end
  if before < 2 then return "a host and a runner should run before the harness ends; saw " .. before end
  if code ~= 0 then return "the host did not exit 0 after the harness ended: " .. tostring(code or why) end
  if left > 0 then return left .. " ymir-server processes of the state root remain" end
end

-- oracle: a call waits on a busy main. Host 1 runs a first worker, so project.db is there when main's runner opens.
-- Host 2 streams slowly, so main's turn runs on; a call from the worker to main waits. After 30 s main publishes
-- x-ymir/oracle {end false}; its seed is the path of a seed file that exists. The probe acts as the app: it calls
-- session/fork {side oracle, seed}; the host forks the oracle, whose oracleImport names the same seed, which becomes
-- the handler of main's calls and takes the call. The probe then removes the seed folder, as the app does. An interrupt makes main idle: main
-- publishes {end true}, the call is main's again (no handler, unread), and the host stops the oracle's runner at once: no process of the oracle session stays.
local function case_oracle(home, project)
  local fake, url = fake_start(home, { "--text", "DONE" })
  local host, socket = host_start(home, url)
  local c = connect(home, socket)
  local session = session_of(c:call("session/create", { root = project }))
  local run = c:call("workers/start", { session = session, task = "first" }).session
  local first = run_end(project, run)
  c.conn:close()
  host:kill()
  host:wait(5000)
  fake:kill()
  if first ~= "done" then return "the first worker is " .. tostring(first) end

  fake, url = fake_start(home, { "--deltas", "300", "--delay", "200", "--text", "tok " })
  host, socket = host_start(home, url)
  c = connect(home, socket)
  c:call("session/subscribe", { session = session, after_seq = 0, root = project })
  c:call("turn/start", { session = session, input = { text = "talk long" } })
  local delta = c:wait(function(e) return e.type == "item.delta" end)
  local question = "which db holds the runs?"
  local sql = ("INSERT INTO mail (at, sender, recipient, text, call, kind, priority)" ..
    " VALUES (%d, '%s', 'sup:%s', '%s', 1, 'call', 'interrupt')")
    :format(math.floor(time.now() * 1000), run, session, question)
  local db = path.join(project, ".ymir", "local", "project.db")
  local inserted = sqlite_run(project, db, sql, false)
  local started = time.now()
  local ask = inserted.ok and c:wait(function(e) return e.type == "x-ymir/oracle" and e.data["end"] == false end, 45000)
  local ask_s = time.now() - started
  local seed = ask and ask.data.seed
  if type(seed) == "string" then guard(home, seed) end
  local seed_text = type(seed) == "string" and fs.read(seed)
  local seed_head = type(seed_text) == "string" and seed_text:match("^[^\n]*") or nil
  local forked = ask and c:call("session/fork", { session = session, side = "oracle", seed = seed, root = project })
  local handler
  local deadline = time.now() + WAIT_MS / 1000
  while ask and time.now() < deadline do
    local rows = project_rows(project, ("SELECT value FROM kv WHERE key = 'oracle_handler:sup:%s'"):format(session))
    handler = rows and rows[1] and rows[1][1]
    if handler and handler:find("^o_") then break end
    time.sleep(0.05)
  end
  local import
  if forked and forked.session then
    local read = c:call("session/read", { session = forked.session, root = project })
    for _, setting in ipairs(read and read.settings or {}) do
      if setting.key == "x-ymir/state" then import = setting.value.oracleImport end
    end
  end
  if seed_head then fs.remove_tree(path.dir(seed)) end
  local ended
  local oracle_before, oracle_left = 0, 0
  if ask then
    if handler and handler:find("^o_") then oracle_before = processes_of(handler) end
    c:call("turn/interrupt", { session = session })
    ended = c:wait(function(e) return e.type == "x-ymir/oracle" and e.data["end"] == true end)
    if handler and handler:find("^o_") then
      oracle_left = processes_of(handler)
      for _ = 1, 50 do
        if oracle_left == 0 then break end
        time.sleep(0.1)
        oracle_left = processes_of(handler)
      end
    end
  end
  local after = project_rows(project, ("SELECT value FROM kv WHERE key = 'oracle_handler:sup:%s'"):format(session))
  -- The call is main's again: no route to an oracle. An idle main may take it into a turn at once.
  local call = project_rows(project, ("SELECT count(*) FROM kv WHERE key = 'route:' || (SELECT id FROM mail WHERE text = '%s')"):format(question))
  c.conn:close()
  host:kill()
  fake:kill()
  if not delta then return "main's turn streams no delta" end
  if not inserted.ok then return "sqlite3: " .. tostring(inserted.error) end
  if not ask then return "no x-ymir/oracle ask: " .. c:text():sub(-600) end
  if ask.data.generation ~= 1 then return "the ask: " .. json.encode(ask.data) end
  if not seed:find("[/\\]oracle[/\\]%.oracle%-%x+%-%x+%-4%x+%-%x+%-%x+[/\\]context%.jsonl$") then
    return "the seed is not the path of a seed file: " .. tostring(seed)
  end
  local head = ('{"type":"session","oracleSeedVersion":1,"source":"%s","generation":1,"id":"'):format(session)
  if not (seed_head and seed_head:find(head, 1, true)) then return "the seed file's first line: " .. tostring(seed_head) end
  if not (import and import.ok and import.seed == seed) then return "the oracle's oracleImport: " .. json.encode(import) end
  if not (forked and forked.session and forked.session == handler) then
    return "the fork " .. json.encode(forked) .. " is not the handler " .. tostring(handler)
  end
  if not (handler and handler:find("^o_")) then return "no oracle handles main's calls: " .. tostring(handler) end
  if not ended then return "no x-ymir/oracle end after the interrupt" end
  if oracle_before < 1 then return "no process of the oracle " .. handler .. " ran" end
  if oracle_left > 0 then return oracle_left .. " processes of the oracle " .. handler .. " remain 5 s after the end" end
  local left = after and after[1] and after[1][1]
  if left and left ~= "" then return "the handler stays after the end: " .. tostring(left) end
  if not (call and call[1] and tostring(call[1][1]) == "0") then return "the call is still routed to the oracle: " .. json.encode(call) end
  print(("oracle: from the call row to the ask %.1f s"):format(ask_s))
end

local bodies = { turn = case_turn, stop = case_stop, reopen = case_reopen, approve = case_approve, orphan = case_orphan,
  workers = case_workers, pin = case_pin, policy = case_policy, restart = case_restart,
  cleanup = case_cleanup, consult = case_consult,
  group_cancel = function(h, p) group_end(h, p, false) end,
  group_stop = function(h, p) group_end(h, p, true) end,
  group_restart = function(h, p) group_end(h, p, false, true) end,
  parentstart = case_parentstart, startpolicy = case_startpolicy, oracle = case_oracle, helpers = case_helpers }
for _, name in ipairs(CASES) do
  if want(name) then run_case(name, bodies[name]) end
end
for name, why in pairs(SKIPPED) do
  if wanted[name] then print("skip " .. name .. ": " .. why) end
end
assert(safe_root.check(base, nil))
assert(fs.remove_tree(base))
os.exit(failed == 0 and 0 or 1)
