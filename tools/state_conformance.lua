-- State conformance between two server binaries (docs: 13-state-layout section 4).
--
--   ymir-server script tools/state_conformance.lua --writer BIN --reader BIN [--reference writer|reader]
--
-- 1. The writer makes a state folder (a private root under the temp folder, one project, one session
--    with one durable event). The reader opens the project and session files with its runner,
--    reads the session and closes. The files keep their contents (WAL checkpoints aside).
-- 2. The same with the roles swapped.
-- 3. After the same workload on both binaries, project.db, session.db, planner.db and trust.db have the same
--    user_version and the same sqlite_schema rows.
-- 4. As 1, and the writer then runs a `!!` line: when it runs it as a bypass line, session.db has
--    the `user_bypass` table with the 13a text and one row; the reader still opens the files and
--    does not change them.
-- 5. The same with the roles swapped.
--
-- With --reverse --reference writer --base DIR, the reference writes the state. DIR is a
-- private folder with a short path for the sockets. The fake_provider next to the writer
-- runs on loopback. The reader checks both session pages, the transcript, plans, workers,
-- and settings on the wire.
-- Each run gets a private HOME (and USERPROFILE) and YMIR_STATE_DIR under its root, never ~/.ymir.
-- The runner gets its requests on stdin (proc.run's stdin option); the database reads go through
-- the script library's sqlite.read. The guard needs POSIX utilities and Git; run it
-- only where a private /tmp fixture is available.
-- Exit 0 when every check passes, 1 when one fails, 2 on a usage error.

local usage = "usage: ymir-server script tools/state_conformance.lua --writer BIN --reader BIN [--reference writer|reader] [--base DIR] [--prove-root | --reverse]\n"
-- With distinct binaries, name the reference side explicitly. Without it compare strictly.
local reference, base, prove_root, reverse
local bins = {}
local i = 1
while i <= #arg do
  local name, value = arg[i], arg[i + 1]
  if name == "--reverse" then
    reverse = true
    i = i - 1
  elseif name == "--prove-root" then
    prove_root = true
    i = i - 1
  elseif name == "--base" and value then
    base = value
  elseif name == "--reference" and (value == "writer" or value == "reader") then
    reference = value
  elseif (name == "--writer" or name == "--reader") and value then
    bins[name:sub(3)] = value
  else
    io.stderr:write(usage)
    os.exit(2)
  end
  i = i + 2
end
if not bins.writer or not bins.reader or (reverse and (reference ~= "writer" or prove_root or not base)) then
  io.stderr:write(usage)
  os.exit(2)
end
for role, bin in pairs(bins) do
  if not (bin:sub(1, 1) == "/" or bin:find("^%a:")) then bins[role] = path.join(fs.cwd(), bin) end
end

local SESSION = "s_conformance"
local TITLE = "conformance"
local RUN_SECONDS = 60
local failures = 0

local function fail(check, text)
  failures = failures + 1
  print(("FAIL check %s: %s"):format(check, text))
end

-- A runner inherits no host, worker or Git selectors. Git and the runner see the same
-- PATH and HOME. The reference's Git resolver itself removes GIT_* from its environment.
local function isolated(argv, cwd, home, stdin)
  local cmd = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "LC_ALL=C",
    "GIT_CONFIG_NOSYSTEM=1", "YMIR_PROC_HARNESS=" .. assert(safe_root.harness()) }
  if home then
    local tmpdir = home
    for _, pair in ipairs({ "HOME=" .. home, "USERPROFILE=" .. home, "TMPDIR=" .. tmpdir,
      "TMP=" .. tmpdir, "TEMP=" .. tmpdir, "YMIR_STATE_DIR=" .. home .. "/.ymir",
      "YMIR_PLANNER_DB=" .. home .. "/.ymir/planner.db" }) do cmd[#cmd + 1] = pair end
  end
  for _, word in ipairs(argv) do cmd[#cmd + 1] = word end
  return proc.run(cmd, { cwd = cwd, stdin = stdin, timeout = RUN_SECONDS })
end

local function output(argv, cwd, home)
  local r = isolated(argv, cwd, home)
  assert(r.ok, table.concat(argv, " ") .. ": " .. r.stderr)
  return (r.stdout:gsub("[\r\n]+$", ""))
end

local function physical(dir)
  return output({ "/bin/pwd", "-P" }, dir)
end

assert(path.sep == "/", "state conformance requires private /tmp fixtures")
local TEMP
if base then
  assert(safe_root.check(base, nil))
  base = physical(base)
  assert(safe_root.check(base, nil))
  assert(not fs.exists(path.join(base, ".git")), "--base must not be a Git repository")
  local uid = output({ "/usr/bin/id", "-u" }, base)
  local found = output({ "/usr/bin/find", ".", "-prune", "-type", "d", "-user", uid,
    "-perm", "0700", "-print" }, base)
  assert(found == ".", "--base must be owned by the caller with mode 0700")
  local template = path.join(base, "s.XXXXXXXX")
  assert(safe_root.check(base, nil, template))
  TEMP = output({ "/usr/bin/mktemp", "-d", template }, base)
  assert(path.dir(TEMP) == base and physical(TEMP) == TEMP, "unexpected mktemp directory")
else
  TEMP = assert(safe_root.new())
end
assert(safe_root.check(TEMP, nil))

local function guard(root, project, cwd, home, ...)
  local state = path.join(home, ".ymir")
  assert(safe_root.check(root, project, cwd, home, state, path.join(state, "planner.db"), ...))
end

local function new_root(label)
  local root = path.join(TEMP, label)
  local proj, home = path.join(root, "proj"), path.join(root, "home")
  guard(root, nil, proj, home)
  assert(not fs.exists(root), "fixture already exists: " .. root)
  assert(fs.mkdir(path.join(home, ".ymir")))
  assert(fs.mkdir(proj))
  guard(root, nil, proj, home)
  output({ "/usr/bin/git", "init", "-q", "--template=" }, proj, home)
  return root
end

-- Before either process can open a DB: the non-worker runner takes its absolute --root;
-- the reference takes the real parent of the absolute Git common dir. Trust is scoped
-- to the working tree. Accept only an ordinary repository where all three agree, and
-- the real launch cwd agrees too. No folder, linked-worktree or missing-Git fallback.
local function preflight(proj, cwd, home)
  local common = output({ "git", "-C", proj, "rev-parse", "--path-format=absolute", "--git-common-dir" }, cwd, home)
  local top = output({ "git", "-C", proj, "rev-parse", "--show-toplevel" }, cwd, home)
  assert(physical(proj) == proj and physical(common) == path.join(proj, ".git") and physical(top) == proj,
    "root guard refused project: expected " .. proj .. ", Git common dir " .. common .. ", tree " .. top)
  assert(physical(cwd) == proj, "root guard refused cwd: expected " .. proj .. ", got " .. cwd)
end

-- Runs a binary's runner on the root's project with these request lines; returns its stdout.
local function run_runner(bin, root, requests, log, trust, cwd, session)
  local proj, home = path.join(root, "proj"), path.join(root, "home")
  cwd = cwd or proj
  local stderr = path.join(root, log .. ".stderr")
  guard(root, proj, cwd, home, stderr)
  preflight(proj, cwd, home)
  local argv = { bin }
  if trust then argv = { bin, "--trust", proj } end
  for _, word in ipairs({ "--run", "--root", proj, "--session", session or SESSION }) do argv[#argv + 1] = word end
  local r = isolated(argv, cwd, home, table.concat(requests, "\n") .. "\n")
  assert(fs.write(stderr, r.stderr))
  return r.stdout, r
end

local function db_file(root, which)
  local state = path.join(root, "proj", ".ymir", "local")
  if which == "trust" or which == "planner" then return path.join(root, "home", ".ymir", which .. ".db") end
  if which == "project" then return path.join(state, "project.db") end
  return path.join(state, "sessions", SESSION, "session.db")
end

-- A column value as SQL text.
local function sql_text(v)
  if v == nil then return "NULL" end
  if math.type(v) == "integer" then return tostring(v) end
  if type(v) == "number" then return ("%.17g"):format(v) end
  return "'" .. v:gsub("'", "''") .. "'"
end

-- The rows of sql as lines, the columns joined by "|"; or nil and a message.
local function query(file, sql)
  local rows, cols = sqlite.read(file, sql)
  if not rows then return nil, cols end
  local out = {}
  for _, row in ipairs(rows) do
    local cells = {}
    for j = 1, #cols do cells[j] = row[j] == nil and "" or tostring(row[j]) end
    out[#out + 1] = table.concat(cells, "|")
  end
  return table.concat(out, "\n")
end

-- The `user_bypass` table, made in place at a session's first `!!` line (13a, session.db).
local USER_BYPASS =
  "CREATE TABLE user_bypass (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, item TEXT NOT NULL,\n" ..
  " author TEXT NOT NULL, client TEXT NOT NULL DEFAULT '', cwd TEXT NOT NULL, command TEXT NOT NULL,\n" ..
  " exit INTEGER, ended_at INTEGER NOT NULL DEFAULT 0);"

-- Tables made in place on first use (13a): a reader may add one when its text is this DDL.
local IN_PLACE = {
  session = {
    "CREATE TABLE agent_message (n INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,\n" ..
      " data TEXT NOT NULL, ctx_window INTEGER NOT NULL DEFAULT 0);",
    USER_BYPASS,
  },
  project = {},
}

-- The schema text of each object (sqlite_schema order), each table's rows after it.
local function dump_text(file)
  local objects, err = sqlite.read(file, "SELECT type, name, sql FROM sqlite_schema ORDER BY rowid;")
  if not objects then return nil, err end
  local out = {}
  for _, o in ipairs(objects) do
    local kind, name, ddl = o[1], o[2], o[3]
    if ddl and not name:find("^sqlite_") then out[#out + 1] = ddl .. ";" end
    if kind == "table" then
      local rows, cols = sqlite.read(file, ('SELECT * FROM "%s" ORDER BY rowid;'):format((name:gsub('"', '""'))))
      if not rows then return nil, cols end
      for _, row in ipairs(rows) do
        local cells = {}
        for j = 1, #cols do cells[j] = sql_text(row[j]) end
        out[#out + 1] = ("INSERT INTO %s VALUES(%s);"):format(name, table.concat(cells, ","))
      end
    end
  end
  return table.concat(out, "\n") .. "\n"
end

local function dump(file, which, before)
  local text, err = dump_text(file)
  if not text or not before then return text, err end
  for _, ddl in ipairs(IN_PLACE[which]) do
    local at = text:find(ddl, 1, true)
    if at and not before:find(ddl, 1, true) then text = text:sub(1, at - 1) .. text:sub(at + #ddl + 1) end
  end
  return text
end

-- Keep shared objects, even if an older schema did not have them. A permitted extra
-- can be absent on the other side; it cannot hide a change to shared DDL or row order.
local EXTRAS = {
  reference = { project = { table = { decision = true }, index = { decision_key = true } } },
  zig = { session = { table = { user_bypass = true } },
          planner = { table = { backlog = true }, index = { backlog_project = true } },
          trust = { table = { trusted_host = true } } },
}
local DATABASES = { "project", "session", "planner", "trust" }

local function schema(file)
  if not fs.exists(file) then return nil, "missing " .. file end
  local version, err = query(file, "PRAGMA user_version;")
  if not version then return nil, err end
  local rows, why = sqlite.read(file, "SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid;")
  if not rows then return nil, why end
  local keys = {}
  for _, row in ipairs(rows) do keys[row[1] .. ":" .. row[2]] = true end
  return { version = version, rows = rows, keys = keys }
end

local function comparable(own, peer, which, role)
  local side = reference and (role == reference and EXTRAS.reference or EXTRAS.zig) or {}
  local allowed = side[which] or {}
  local lines = { own.version }
  for _, row in ipairs(own.rows) do
    local kind, name = row[1], row[2]
    if peer.keys[kind .. ":" .. name] or not (allowed[kind] and allowed[kind][name]) then
      lines[#lines + 1] = table.concat({kind, name, row[3], row[4] or ""}, "|")
    end
  end
  return table.concat(lines, "\n")
end

-- The lines of `a` missing from `b` and of `b` missing from `a`, at most 20 of each.
local function line_diff(a, b)
  local function set(text)
    local s = {}
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do s[line] = true end
    return s
  end
  local sa, sb, out = set(a), set(b), {}
  local function missing(text, other, mark)
    local n = 0
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
      if not other[line] and n < 20 then
        out[#out + 1] = mark .. " " .. line
        n = n + 1
      end
    end
  end
  missing(a, sb, "-")
  missing(b, sa, "+")
  return table.concat(out, "\n")
end

local function runner_message(line)
  local ok, message = pcall(json.decode, line)
  if ok and type(message) == "table" and message.jsonrpc == "2.0" then return message end
end

local function ready_seq(out)
  for line in out:gmatch("[^\n]+") do
    local message = runner_message(line)
    if message and message.method == "runner/ready" and message.id == nil then
      local params = message.params
      if type(params) == "table" and type(params.session) == "string" and
        math.type(params.last_seq) == "integer" and params.last_seq >= 0 then
        return params.last_seq
      end
    end
  end
end

local WRITE = {
  ('{"jsonrpc":"2.0","id":1,"method":"session/update","params":{"session":"%s","title":"%s"}}'):format(SESSION, TITLE),
  ('{"jsonrpc":"2.0","id":2,"method":"session/read","params":{"session":"%s"}}'):format(SESSION),
}
-- The workload of checks 4 and 5: a `!!` line after the write. A writer that runs it as a bypass
-- line (its item has `x-ymir/bypass`) has made `user_bypass` with the 13a text; EOF ends the line.
local WRITE_BYPASS = {
  WRITE[1],
  WRITE[2],
  ('{"jsonrpc":"2.0","id":4,"method":"command/exec","params":{"session":"%s","command":"echo conformance",' ..
    '"x-ymir/bypass":true,"author":{"id":"u_conformance","name":"","via":"local"}}}'):format(SESSION),
}
local READ = {
  ('{"jsonrpc":"2.0","id":3,"method":"session/read","params":{"session":"%s"}}'):format(SESSION),
}

-- Find the response to this request, not a notification or another request's result.
local function response(out, id)
  for line in out:gmatch("[^\n]+") do
    local message = runner_message(line)
    if message and message.id == id and message.method == nil then return message end
  end
end

-- Both hosts share this fixture, but only the reference runs a turn or writes settings.
local function reverse_state()
  local root = new_root("r")
  local proj, home = path.join(root, "proj"), path.join(root, "home")
  local out, run = run_runner(bins.writer, root, WRITE, "writer", true)
  assert(run.ok and ready_seq(out), "reference did not open the fixture: " .. run.stderr .. out)
  local index_count_sql = "SELECT count(*) FROM session;"
  local project_file = db_file(root, "project")
  assert(query(project_file, index_count_sql) == "0", "fixture already has index rows")
  local prompt = "Read the reference transcript"
  local plan_title, step_title = "Reference plan", "Reference step"
  local code = [[
    local p = plan{title="Reference plan", steps={"Reference step"}}
    local w = start{task="Report the fixture result", plan=p.plan, step=1, worktree=false,
      model="fake/m", scout_skip="The fixture has no source files"}
    text(w)
  ]]
  local rules = path.join(root, "rules.tsv")
  local args = json.encode({ language = "lua", code = code })
  guard(root, proj, proj, home, rules)
  assert(fs.write(rules, ("user\t%s\tcodemode\t%s\n"):format(prompt, args)))
  output({ "git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
    "commit", "--allow-empty", "-qm", "Make the fixture" }, proj, home)
  local function env()
    local tmpdir = home
    return { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "HOME=" .. home, "TMPDIR=" .. tmpdir,
      "YMIR_STATE_DIR=" .. path.join(home, ".ymir"),
      "GIT_CONFIG_NOSYSTEM=1", "YMIR_PROC_HARNESS=" .. assert(safe_root.harness()),
      "YMIR_TOOLS=all", "YMIR_MODEL=fake/m",
      "YMIR_PROVIDER_FAKE_MODELS=m" }
  end
  local function with_args(argv, extra)
    for _, word in ipairs(extra) do argv[#argv + 1] = word end
    return argv
  end
  local handles, connections = {}, {}
  local function start_host(role, url)
    local listen_dir = path.join(root, role == "writer" and "w" or "z")
    local zig_socket = path.join(listen_dir, "server.sock")
    guard(root, proj, proj, home, listen_dir, zig_socket)
    local listen = "unix:" .. listen_dir
    local argv = with_args(env(), { "YMIR_PROVIDER_FAKE_URL=" .. url, bins[role], "--host",
      "--project", proj, "--listen", listen })
    local host = assert(proc.spawn(argv, { cwd = proj }))
    handles[#handles + 1] = host
    local ready = host:read_line(RUN_SECONDS * 1000)
    local socket = ready and ready:match("^ready unix:(%S+)$")
    assert(socket == listen_dir or socket == zig_socket,
      role .. " did not start: " .. tostring(ready)
      .. " " .. host:stderr())
    guard(root, proj, proj, home, socket)
    local conn = assert(sock.connect(socket))
    connections[#connections + 1] = conn
    local client = { id = 0, events = {} }
    local function take()
      local line, err = conn:recv(1000)
      if not line then return nil, err end
      local message = json.decode(line)
      if message.method == "event" then
        client.events[#client.events + 1] = message.params
      end
      return message
    end
    function client.call(method, params)
      client.id = client.id + 1
      local request = { jsonrpc = "2.0", id = client.id, method = method, params = params }
      assert(conn:send(json.encode(request)))
      local deadline = time.now() + RUN_SECONDS
      for _ = 1, 10000 do
        if time.now() >= deadline then break end
        local message = take()
        if message and message.id == client.id and not message.method then
          return assert(message.result, method .. ": " .. json.encode(message.error))
        end
      end
      error(method .. ": no reply")
    end
    function client.completed(session)
      local deadline = time.now() + RUN_SECONDS
      local at = 1
      for _ = 1, 10000 do
        if time.now() >= deadline then break end
        local event = client.events[at]
        if event then
          at = at + 1
          if event.session == session and event.type == "turn.completed" then return event end
        else
          take()
        end
      end
      error("the reference turn did not complete")
    end
    local hello = client.call("initialize", { protocol_version = 1,
      client_info = { name = "state conformance", version = "1" } })
    assert(conn:send('{"jsonrpc":"2.0","method":"initialized"}'))
    return client, hello
  end

  local ok, why = pcall(function()
    local fake_bin = path.join(path.dir(bins.writer), "fake_provider")
    guard(root, proj, proj, home, rules)
    local fake = assert(pty.spawn(with_args(env(), { fake_bin, "--rules", rules,
      "--text", "Reference reply" }), { cols = 200, rows = 5, cwd = proj }))
    handles[#handles + 1] = fake
    assert(fake:wait_for("/v1", 10000), "the fake provider did not start: " .. fake:screen())
    local url = assert(fake:screen():match("http://127%.0%.0%.1:%d+/v1"))
    local writer = start_host("writer", url)
    local created = writer.call("session/create", { root = proj }).session
    local newest = type(created) == "table" and created.id or created
    assert(type(newest) == "string" and newest ~= SESSION, "reference did not create a session")
    writer.call("session/subscribe", { session = newest, after_seq = 0 })
    writer.call("turn/start", { session = newest, input = { text = prompt } })
    local ended = writer.completed(newest)
    assert(ended.data.status == "completed", "reference turn: " .. json.encode(ended.data))
    local expected_settings = { project = { mode = "ask" }, session = { mode = "read-only" } }
    for scope, values in pairs(expected_settings) do
      writer.call("settings/write", { session = newest, scope = scope, values = values })
    end
    local plans = assert(sqlite.read(db_file(root, "planner"), "SELECT id, title FROM plan"))
    assert(#plans == 1 and plans[1][2] == plan_title, "reference did not write the plan")
    local plan_id = plans[1][1]
    local workers = assert(sqlite.read(project_file, [[
      SELECT id, state FROM run WHERE json_extract(data, '$.plan') > 0
    ]]))
    assert(#workers == 1, "reference did not write a worker")
    local run_id = workers[1][1]

    table.remove(connections):close()
    table.remove(handles):kill()
    local reader, hello = start_host("reader", url)
    local project = hello.host.projects[1]
    assert(project.root == proj, "initialize did not list the fixture's root")
    local listed = reader.call("project/sessions", { project = project.id, limit = 1 })
    assert(#listed.sessions == 1 and listed.sessions[1].id == newest and listed.next,
      "the first page did not list the newest session")
    assert(listed.sessions[1].title == prompt, "the list did not use the first user message")
    local older = reader.call("project/sessions", { project = project.id, before = listed.next })
    assert(#older.sessions == 1 and older.sessions[1].id == SESSION and not older.next,
      "the second page did not list the older session")
    assert(older.sessions[1].title == TITLE, "the list did not use the saved title")
    local snap = reader.call("session/subscribe", { session = newest, snapshot = "full" }).snapshot
    assert(snap and snap.session.id == newest, "wrong session snapshot")
    local user, reply = false, false
    for _, item in ipairs(snap.items or {}) do
      if item.kind == "user_message" and item.data.text == prompt then user = true end
      if item.kind == "agent_message" and item.data.text == "Reference reply" then reply = true end
    end
    assert(user, "the snapshot lost the user message")
    assert(reply, "the snapshot lost the reply")
    local plan_rows = reader.call("plan/read", { project = project.id }).plans or {}
    assert(#plan_rows == 1 and plan_rows[1].id == plan_id and plan_rows[1].title == plan_title,
      "the planner list lost the reference plan")
    local step = plan_rows[1].steps and plan_rows[1].steps[1]
    assert(step and step.title == step_title and step.step == 1 and step.worker == run_id,
      "the plan lost the reference step or its worker")
    local runs = reader.call("workers/list", { session = newest }).workers or {}
    assert(#runs == 1 and runs[1].session == run_id and runs[1].plan == plan_id and runs[1].step == 1,
      "the worker list lost the reference run or its plan link")
    for scope, values in pairs(expected_settings) do
      local key, value = next(values)
      local settings = reader.call("settings/read", { session = newest, scope = scope,
        keys = { key } }).settings or {}
      assert(#settings == 1 and settings[1].key == key and settings[1].value == value,
        "the settings read lost the " .. scope .. " override: " .. json.encode(settings))
    end
    assert(query(project_file, index_count_sql) == "0", "the reader wrote session index rows")
  end)
  for _, conn in ipairs(connections) do conn:close() end
  for at = #handles, 1, -1 do handles[at]:kill() end
  assert(ok, why)
  print("reverse state: sessions, transcript, plan, worker and setting passed; index unchanged")
end

if reverse then
  local ok, why = pcall(reverse_state)
  assert(safe_root.check(TEMP, nil))
  assert(fs.remove_tree(TEMP))
  assert(ok, why)
  return
end

-- Exercise the production launch path. A bad cwd and a redirected common dir are
-- independent errors. The fake outside project is also inside this private fixture.
if prove_root then
  local a = new_root("A")
  local proj, home = path.join(a, "proj"), path.join(a, "home")
  local b = path.join(TEMP, "B")
  guard(TEMP, nil, b, home)
  assert(fs.mkdir(b))
  output({ "/usr/bin/git", "init", "-q", "--template=" }, b, home)
  guard(TEMP, b, b, home)
  local function listing()
    return output({ "find", ".", "-print" }, b, home)
  end
  local before = listing()
  local function unchanged()
    assert(not fs.exists(path.join(b, ".ymir")), "B acquired project state")
    assert(listing() == before, "B tree listing changed")
  end
  local function refuses(cwd, reason)
    for _, role in ipairs({ "writer", "reader" }) do
      local ok, err = pcall(run_runner, bins[role], a, WRITE, "refused", true, cwd)
      assert(not ok, "expected root guard to refuse " .. reason .. ": " .. tostring(err))
    end
    assert(not fs.exists(path.join(proj, ".ymir")), "A acquired state on refusal")
    assert(not fs.exists(db_file(a, "trust")), "trust DB opened on refusal")
    unchanged()
    print("refused " .. reason .. " before launch; B/.ymir absent; B listing unchanged")
  end
  refuses(b, "cwd")
  local dotgit, saved = path.join(proj, ".git"), path.join(a, "saved-git")
  assert(os.rename(dotgit, saved))
  assert(fs.write(dotgit, "gitdir: " .. path.join(b, ".git") .. "\n"))
  refuses(proj, "project")
  assert(os.remove(dotgit))
  assert(os.rename(saved, dotgit))
  local expected = {}
  for _, role in ipairs({ "writer", "reader" }) do
    local id = "s_proof_" .. role
    local read = json.encode({ jsonrpc = "2.0", id = 3, method = "session/read", params = { session = id } })
    local out, r = run_runner(bins[role], a, { read }, role, false, proj, id)
    local reply = response(out, 3)
    assert(r.ok and reply and reply.result and reply.result.session.id == id, r.stderr .. out)
    local file = path.join(proj, ".ymir/local/sessions", id, "session.db")
    assert(query(file, "SELECT id FROM meta WHERE k = 0;") == id, "missing proof session: " .. file)
    expected[file] = true
    print(role .. " session confirmed: " .. file)
  end
  for file in output({ "find", TEMP, "-name", "session.db", "-print" }, TEMP):gmatch("[^\n]+") do
    assert(expected[file], "unexpected session DB: " .. file)
    expected[file] = nil
  end
  assert(not next(expected), "a proof session disappeared")
  unchanged()
  print("A/B proof passed; sessions only under " .. proj .. "; B listing unchanged: " .. b)
  return
end

-- One writes, the other reads. Returns the root for the schema check.
local function cross(check, writer, reader, workload)
  local root = new_root("check" .. check)
  local out, r = run_runner(writer, root, workload, "writer")
  if ready_seq(out) == nil then
    fail(check, ("the writer did not open: %s %s"):format(out, r.stderr or ""))
    return root
  end
  local update = response(out, 1)
  if not update or type(update.result) ~= "table" then
    fail(check, "the writer's session/update failed: " .. out)
  end
  if workload == WRITE_BYPASS and out:find('"x-ymir/bypass":true', 1, true) then
    local ddl, err = query(db_file(root, "session"), "SELECT sql FROM sqlite_schema WHERE name = 'user_bypass';")
    if not ddl or ddl == "" then
      fail(check, "the writer ran a !! line but session.db has no user_bypass table: " .. tostring(err))
    elseif ddl .. ";" ~= USER_BYPASS then
      fail(check, "the user_bypass table is not the 13a text:\n" .. ddl)
    elseif (query(db_file(root, "session"), "SELECT count(*) FROM user_bypass;")) ~= "1" then
      fail(check, "the !! line did not write one user_bypass row")
    end
  end
  local before = {}
  for _, which in ipairs({ "project", "session" }) do
    local text, err = dump(db_file(root, which), which)
    if not text then fail(check, which .. ".db: " .. tostring(err)) end
    before[which] = text
  end
  local seq_written = tonumber(query(db_file(root, "session"), "SELECT COALESCE(MAX(seq), 0) FROM event;") or "")

  local read_out, read_r = run_runner(reader, root, READ, "reader")
  local seq = ready_seq(read_out)
  if seq == nil then
    fail(check, ("the reader refused the writer's files: %s %s"):format(read_out, read_r.stderr or ""))
  elseif seq ~= seq_written then
    fail(check, ("the reader's last_seq %d is not the writer's %s"):format(seq, tostring(seq_written)))
  end
  local reply = response(read_out, 3)
  local session = reply and type(reply.result) == "table" and reply.result.session
  if type(session) ~= "table" or session.title ~= TITLE then
    fail(check, "the reader's session/read did not return the title: " .. read_out)
  end
  for _, which in ipairs({ "project", "session" }) do
    local after = dump(db_file(root, which), which, before[which])
    if before[which] and after ~= before[which] then
      fail(check, ("the reader changed %s.db:\n%s"):format(which, line_diff(before[which], after or "")))
    end
  end
  print(("check %s: %s writes, %s reads, last_seq %s"):format(check, writer, reader, tostring(seq)))
  return root
end

local root_a = cross(1, bins.writer, bins.reader, WRITE)
local root_b = cross(2, bins.reader, bins.writer, WRITE)
local root_c = cross(4, bins.writer, bins.reader, WRITE_BYPASS)
local root_d = cross(5, bins.reader, bins.writer, WRITE_BYPASS)

-- Separate writer-only roots: the reader can add first-use tables on open.
local function schema_root(role, label)
  local bin = bins[role]
  local root = new_root(label)
  local created, create = run_runner(bin, root, WRITE, "create", true)
  local update = response(created, 1)
  local session = update and update.result and update.result.session
  if not create.ok or not session or session.id ~= SESSION or session.title ~= TITLE then
    fail(3, role .. " session/update: " .. created .. " " .. create.stderr)
    return root
  end
  -- Both requests must read the planner. The reference rejects an absent plan after looking
  -- it up. The other runner lists the empty project backlog from planner.db.
  local request = { jsonrpc = "2.0", id = 5, method = "x-ymir/backlog/list", params = { session = SESSION } }
  if role == reference then
    request.method = "x-ymir/continuation"
    request.params.value = json.encode({ action = "arm", plan = 1, first = 1, last = 1, budget = 1, generation = 0 })
  end
  local out, result = run_runner(bin, root, { json.encode(request) }, "reopen")
  local reply = response(out, 5)
  local found
  if role == reference then
    found = reply and reply.error and reply.error.code == -32602 and reply.error.message == "continuation rejected"
      and out:find("Disabled (Foreign_Plan)", 1, true)
  else
    local items = reply and reply.result and reply.result.items
    found = type(items) == "table" and next(items) == nil
  end
  if not result.ok or not ready_seq(out) or not found then
    fail(3, role .. " planner lookup: " .. out .. " " .. result.stderr)
  end
  return root
end
local schema_a, schema_b = schema_root("writer", "a"), schema_root("reader", "b")
for _, which in ipairs(DATABASES) do
  local sa, err_a = schema(db_file(schema_a, which))
  local sb, err_b = schema(db_file(schema_b, which))
  local a = sa and sb and comparable(sa, sb, which, "writer")
  local b = sa and sb and comparable(sb, sa, which, "reader")
  if not a or not b then
    fail(3, ("%s.db: %s"):format(which, tostring(err_a or err_b)))
  elseif a ~= b then
    fail(3, ("%s.db: the schemas differ (- %s, + %s):\n%s"):format(which, bins.writer, bins.reader, line_diff(a, b)))
  else
    print(("check 3: %s.db schema equal (user_version %s)"):format(which, a:match("^(%d+)") or "?"))
  end
end

print(("state conformance: %d failure(s); roots %s"):format(failures,
  table.concat({ root_a, root_b, root_c, root_d, schema_a, schema_b }, ", ")))
os.exit(failures == 0 and 0 or 1)
