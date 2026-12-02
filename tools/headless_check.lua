-- The headless check: the GUI's headless scripts (ui/gui/testdata/headless) on the ymir binary.
--
--   ymir-server script tools/headless_check.lua GUI [SCRIPT...]
--
-- GUI is the ymir binary (`zig build gui -Dgui`). With no SCRIPT the check runs every script of
-- the folder and its subfolders but lib/ (shared defs), less the ones in SKIP; a SCRIPT is a name
-- (`ask`, `p246_matrix/stop`) or a path, and a named script runs even when SKIP lists it. Each
-- script runs as `GUI --headless SCRIPT` with a clean environment (`env -i`), a private HOME and
-- state folder under a short root in /tmp, its own working folder (shots go there), a timeout and
-- a low priority (`nice`), at most JOBS_MAX at once. The run makes its root (it must not exist
-- yet) and deletes only its validated root. Real mode uses a fresh root in /tmp and refuses
-- YMIR_HEADLESS_ROOT. A fixture run can name a new direct child of /tmp with that variable.
--
-- YMIR_VIEW_COMPARE=1 compares retained views with immediate output and reports totals.
-- YMIR_HEADLESS_OFFLINE=1 runs macOS fixtures with IP denied and UNIX sockets in the test root.
--
-- SKIP: one line per script, `NAME: reason`; `#` lines are comments. Every skipped script needs
-- a reason.
--
-- YMIR_HEADLESS_REAL=1: only the scripts whose first line is `# real ARGS` run, one at a time,
-- on the real host with `ymir-server fake-provider ARGS` as model fake/m. The server is next to
-- GUI (or YMIR_SERVER). Without it, those scripts are skipped.
--
-- Prints `ok NAME`, `FAIL NAME: reason` with the last lines of the app's output,
-- `skip NAME: reason`, and `headless: P passed, F failed, S skipped`. Exit 0 when no script
-- failed, 1 when one failed, 2 on a usage error.

local gui = arg[1]
if not gui then
  io.stderr:write("usage: ymir-server script tools/headless_check.lua GUI [SCRIPT...]\n")
  os.exit(2)
end
local PATH_PARTS_MAX = 256
-- An absolute path with no `.` or `..` parts.
local function absolute(p)
  if not (p:sub(1, 1) == "/" or p:find("^%a:")) then p = path.join(fs.cwd(), p) end
  local parts = {}
  for part in p:gmatch("[^/]+") do
    assert(#parts < PATH_PARTS_MAX, "headless: a path has too many parts: " .. p)
    if part == ".." then
      if #parts > 0 then parts[#parts] = nil end
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  local lead = p:sub(1, 1) == "/" and "/" or ""
  return lead .. table.concat(parts, "/")
end
gui = absolute(gui)
if not fs.exists(gui) then
  io.stderr:write("headless: no ymir at " .. gui .. "\n")
  os.exit(2)
end

local TOOLS_DIR = path.dir(absolute(arg[0]))
local FOLDER = path.join(path.dir(TOOLS_DIR), "ui/gui/testdata/headless")
local JOBS_MAX = 4
local TIMEOUT_S = 180
local TAIL_LINES = 8
local POLL_MS = 20
local READY_MS = 10000
local VIEW_COMPARE = env.get("YMIR_VIEW_COMPARE") == "1"
local view_totals = { 0, 0, 0, 0 }
local REAL = env.get("YMIR_HEADLESS_REAL") == "1"
local OFFLINE = env.get("YMIR_HEADLESS_OFFLINE") == "1"
local SERVER = absolute(env.get("YMIR_SERVER") or path.join(path.dir(gui), "ymir-server"))
-- The fixture builders (`tools/headless_fixture.lua`): a script with one starts in its
-- BASE/launch with `--fixture BASE/fixture.jsonl`.
local FIXTURES = path.join(TOOLS_DIR, "headless_fixture.lua")
local FIXTURE_TIMEOUT_S = 120

local passed, failed, skipped = 0, 0, 0
local function skip(name, why)
  skipped = skipped + 1
  print("skip " .. name .. ": " .. why)
end

-- The skip list: NAME -> reason.
local function read_skips()
  local skips = {}
  local text = fs.read(path.join(FOLDER, "SKIP")) or ""
  local number = 0
  for line in text:gmatch("[^\n]*") do
    number = number + 1
    if line ~= "" and not line:find("^%s*#") then
      local name, why = line:match("^%s*([^:%s]+)%s*:%s*(.-)%s*$")
      if not name or why == "" then
        io.stderr:write(("headless: SKIP line %d has no `NAME: reason`: %s\n"):format(number, line))
        os.exit(2)
      end
      skips[name] = why
    end
  end
  return skips
end

-- The scripts of the folder: names without .txt, sorted, lib/ left out.
local function all_scripts()
  local names = {}
  local function walk(dir, prefix, depth)
    if depth > 4 then return end
    for _, entry in ipairs(assert(fs.list(dir))) do
      local full = path.join(dir, entry)
      if fs.is_dir(full) then
        if not (prefix == "" and entry == "lib") then
          walk(full, prefix .. entry .. "/", depth + 1)
        end
      elseif path.ext(entry) == ".txt" then
        names[#names + 1] = prefix .. entry:sub(1, -5)
      end
    end
  end
  walk(FOLDER, "", 0)
  table.sort(names)
  return names
end

-- The fake provider's arguments of a `# real ARGS` first line, or nil.
local function real_args(file)
  local first = (fs.read(file) or ""):match("^[^\n]*")
  local rest = first:match("^#%s*real%s*(.*)$")
  if not rest then return nil end
  local args = {}
  for word in rest:gmatch("%S+") do args[#args + 1] = word end
  return args
end

local PATH = "/usr/bin:/bin"
-- Set root only after exclusive creation and the first ownership check.
local root, root_id, temp, uid, system

local function line_of(r)
  assert(r.ok and not r.truncated, "missing or incomplete output: " .. tostring(r.stderr))
  return assert(r.stdout:match("^([^\r\n]+)\n$"), "expected one output line")
end

local function physical(dir)
  return line_of(proc.run({ "/bin/pwd", "-P" }, { cwd = dir, timeout = 10 }))
end

local function outside_checkout(dir)
  for _ = 1, PATH_PARTS_MAX do
    assert(dir:lower() ~= "/users/vallahor/projects", "refuse project subtree: " .. dir)
    -- Listing must succeed; a stat error is not evidence that no .git entry exists.
    for _, name in ipairs(assert(fs.list(dir))) do
      assert(name:lower() ~= ".git", "refuse checkout ancestor: " .. dir)
    end
    if dir == "/" then return end
    dir = path.dir(dir)
  end
  error("too many root ancestors")
end

local function system_line(argv)
  local clean = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin" }
  for _, a in ipairs(argv) do clean[#clean + 1] = a end
  return line_of(proc.run(clean, { timeout = 10 }))
end

local function private_id(dir)
  assert(path.dir(dir) == temp and physical(dir) == dir, "refuse root escape: " .. dir)
  outside_checkout(dir)
  local stat = system == "Darwin" and { "/usr/bin/stat", "-f", "%d:%i:%u:%Lp", dir }
    or { "/usr/bin/stat", "-c", "%d:%i:%u:%a", dir }
  local id = system_line(stat)
  local owner, mode = id:match("^%d+:%d+:(%d+):(%d+)$")
  assert(owner == uid and mode == "700", "refuse non-private headless root: " .. dir)
  return id
end

local function check_root()
  assert(safe_root.check(root, nil))
  assert(private_id(root) == root_id, "refuse changed headless root: " .. root)
end

local function make_root()
  local wanted = env.get("YMIR_HEADLESS_ROOT")
  if REAL and wanted ~= nil then
    error("refuse YMIR_HEADLESS_ROOT in real mode: " .. wanted .. "; unset it to use a fresh root")
  end
  if wanted == nil then
    local made
    if REAL then
      temp = physical("/tmp")
      assert(temp == "/tmp" or temp == "/private/tmp", "refuse redirected /tmp: " .. temp)
      local created = system_line({ "/usr/bin/mktemp", "-d", "/tmp/yh.XXXXXXXX" })
      local name = assert(created:match("^/tmp/(yh%.[%w]+)$"))
      made = path.join(temp, name)
      assert(safe_root.check(made, nil))
    else
      made = assert(safe_root.new())
      temp = path.dir(made)
    end
    uid = system_line({ "/usr/bin/id", "-u" })
    system = system_line({ "/usr/bin/uname", "-s" })
    root_id = private_id(made)
    root = made
    if REAL then print("private root: " .. root) end
    return
  end
  temp = physical("/tmp")
  assert(temp == "/tmp" or temp == "/private/tmp", "refuse redirected /tmp: " .. temp)
  -- A fixture override must name a new direct child, never an existing tree.
  local name = wanted:match("^/tmp/([%w_.-]+)$")
    or wanted:match("^/private/tmp/([%w_.-]+)$")
  assert(name and name ~= "." and name ~= ".." and physical(path.dir(wanted)) == temp,
    "refuse YMIR_HEADLESS_ROOT: " .. wanted)
  local made = path.join(temp, name)
  assert(safe_root.check(made, nil))
  local r = proc.run({ "/bin/mkdir", "-m", "700", made }, { timeout = 10 })
  assert(r.ok, "refuse existing or unavailable root: " .. wanted)
  assert(safe_root.check(made, nil))
  uid = system_line({ "/usr/bin/id", "-u" })
  system = system_line({ "/usr/bin/uname", "-s" })
  root_id = private_id(made)
  root = made
  if REAL then print("private root: " .. root) end
end

-- A symlink under a lexical prefix is not containment. Require the exact physical directory.
local function checked_dir(dir)
  assert(dir:sub(1, #root + 1) == root .. "/" and physical(dir) == dir,
    "refuse path escape: " .. dir)
  return dir
end

local function child_dir(parent, name)
  assert(name:match("^[%w_-]+$"), "invalid directory name")
  local dir = path.join(parent, name)
  assert(safe_root.check(root, nil, dir))
  if parent == root then check_root() else checked_dir(parent) end
  local r = proc.run({ "/bin/mkdir", "-m", "700", dir }, { timeout = 10 })
  assert(r.ok, "refuse existing or unavailable directory: " .. dir)
  return checked_dir(dir)
end

-- The suite name of a script given by name or path: its path under FOLDER without `.txt`
-- (`ask`, `p246_matrix/stop`), so SKIP and the fixture builders know it in both forms. A file
-- outside the suite keeps its own path as its name. Nil: no such script.
local function suite_name(name)
  local file = name
  if not (fs.exists(file) and not fs.is_dir(file)) then file = path.join(FOLDER, name .. ".txt") end
  if not fs.exists(file) then return nil end
  file = absolute(file)
  local prefix = FOLDER .. "/"
  if file:sub(1, #prefix) == prefix then return file:sub(#prefix + 1):gsub("%.txt$", ""), file end
  return (name:gsub("%.txt$", "")), file
end

-- Use the physical path of the private root. Seatbelt matches the UNIX socket path, not IP.
local offline_profile
local function check_offline()
  assert(system == "Darwin" and not REAL, "offline mode needs macOS fixtures")
  assert(root:match("^/private/tmp/[%w_.-]+$"), "refuse unsafe offline root: " .. root)
  offline_profile = '(version 1) (allow default) (deny network*)\n' ..
    '(allow network-bind network-inbound (local unix-socket (subpath "' .. root .. '")))\n' ..
    '(allow network-outbound (remote unix-socket (subpath "' .. root .. '")))'
  local probe = proc.run({ "/usr/bin/env", "-i", "/usr/bin/sandbox-exec", "-p", offline_profile,
    "/usr/bin/nc", "-n", "-v", "-z", "-G", "1", "127.0.0.1", "9" }, { timeout = 5 })
  assert(probe.exit == 1 and (probe.stderr or ""):find("Operation not permitted", 1, true),
    "offline mode did not deny the IP connect: " .. tostring(probe.stderr))
  print("IP connect denied; UNIX sockets allowed in " .. root)
end

-- A clean environment: only these variables.
local function clean(argv, vars)
  local out = { "/usr/bin/env", "-i", "PATH=" .. PATH }
  out[#out + 1] = "GIT_CONFIG_NOSYSTEM=1"
  out[#out + 1] = "YMIR_PROC_HARNESS=" .. assert(safe_root.harness())
  for _, name in ipairs({ "HOME", "TMPDIR", "YMIR_STATE_DIR", "YMIR_PROVIDER_FAKE_URL",
    "YMIR_PROVIDER_FAKE_MODELS", "YMIR_MODEL", "YMIR_HEADLESS_REAL", "YMIR_HEADLESS_FILES",
    "YMIR_VIEW_COMPARE", "YMIR_GITHUB_FAKE" }) do
    if vars[name] then out[#out + 1] = name .. "=" .. vars[name] end
  end
  if offline_profile then
    out[#out + 1] = "/usr/bin/sandbox-exec"
    out[#out + 1] = "-p"
    out[#out + 1] = offline_profile
  end
  for _, a in ipairs(argv) do out[#out + 1] = a end
  return out
end

local function tail_of(lines, stderr)
  local out = {}
  for _, line in ipairs(lines) do out[#out + 1] = line end
  for line in (stderr or ""):gmatch("[^\n]+") do out[#out + 1] = line end
  local first = math.max(1, #out - TAIL_LINES + 1)
  local kept = {}
  for i = first, #out do kept[#kept + 1] = "    " .. out[i]:sub(1, 400) end
  return table.concat(kept, "\n")
end

-- Verify the launch choices over the private host socket, not from a retained UI frame.
local function check_new_chat(job, started)
  local connection, why = sock.connect(job.socket)
  if not connection then return false, why end
  local ok, failure = pcall(function()
    local id = 0
    local function call(method, params)
      id = id + 1
      assert(connection:send(json.encode({ jsonrpc = "2.0", id = id,
        method = method, params = params })))
      for _ = 1, 16 do
        local message = json.decode(assert(connection:recv(1000)))
        if message.id == id then
          return assert(message.result, method .. ": " .. json.encode(message.error))
        end
      end
      error(method .. ": no reply")
    end
    call("initialize", { protocol_version = 1,
      client_info = { name = "new chat receiver", version = "1" } })
    assert(connection:send('{"jsonrpc":"2.0","method":"initialized"}'))
    local sessions = call("project/sessions", { root = job.project, limit = 2 }).sessions or {}
    assert(#sessions == (started and 1 or 0), "wrong number of sessions")
    if not started then return end
    local function settings(params)
      local out = {}
      for _, setting in ipairs(call("settings/read", params).settings) do
        out[setting.key] = setting.value
      end
      return out
    end
    local launch = settings({ session = "", root = job.project })
    assert(launch.mode == "ask", "project did not save Ask")
    assert(launch.model == "fake/m", "project did not save the model")
    assert(launch.thinking == "adaptive", "project did not save Thinking")
    local session = sessions[1].id
    local effective = settings({ session = session, keys = { "mode" } })
    assert(effective.mode == "ask", "new session did not receive Ask")
    local pinned = settings({ session = session, scope = "session",
      keys = { "model", "thinking" } })
    assert(pinned.model == launch.model, "new session did not pin the model")
    assert(pinned.thinking == launch.thinking, "new session did not pin Thinking")
  end)
  connection:close()
  return ok, failure
end

local function finish(job, exit, why)
  if exit == 0 and job.name == "real_plain_folder" then
    if fs.exists(path.join(job.project, ".git")) then
      exit, why = 1, "the plain project gained a .git entry"
    elseif fs.read(path.join(job.project, "plain-file.txt")) ~=
      "First line.\nSecond line.\nEdited plain folder contents.\n"
    then
      exit, why = 1, "the tool did not change the expected line on disk"
    end
  end
  if exit == 0 and job.name == "real_new_chat" then
    local ok, failure = check_new_chat(job, true)
    if not ok then exit, why = 1, failure end
  end
  if exit == 0 and job.name == "usage_gpt_direct" then
    local expected = "https://chatgpt.com/settings/usage"
    local count = 0
    for _, line in ipairs(job.lines) do
      if line:match("^https?://") then
        count = count + 1
        if line ~= expected then exit, why = 1, "wrong usage website: " .. line end
      end
    end
    if count ~= 1 then exit, why = 1, "expected one usage website, got " .. count end
    if exit == 0 then print(expected) end
  end
  if VIEW_COMPARE then
    local counts = {}
    for _, line in ipairs(job.lines) do
      counts = { line:match(
        "^views: (%d+) builds, (%d+) replays, (%d+) compares, (%d+) mismatches$") }
      if counts[1] then break end
    end
    if counts[1] then
      for i = 1, 4 do view_totals[i] = view_totals[i] + tonumber(counts[i]) end
      if tonumber(counts[4]) ~= 0 then exit, why = 1, "view comparison failed" end
    elseif exit == 0 then
      exit, why = 1, "no view comparison totals"
    end
  end
  if exit == 0 then
    passed = passed + 1
    print("ok   " .. job.name)
  else
    failed = failed + 1
    local tail = tail_of(job.lines, job.handle:stderr())
    print(("FAIL %s: %s\n%s"):format(job.name, why or ("exit " .. tostring(exit)), tail))
  end
end

-- One script's private root: HOME, state, TMPDIR and the working folder.
local function vars_of(index)
  local base = child_dir(root, tostring(index))
  local vars = { root = base, HOME = child_dir(base, "home"),
    YMIR_STATE_DIR = child_dir(base, "state"),
    TMPDIR = child_dir(base, "tmp") }
  return vars, child_dir(base, "work")
end

local function guard(project, cwd, vars, ...)
  local socket = path.join(vars.YMIR_STATE_DIR, "run", "host", "server.sock")
  assert(safe_root.check(vars.root, project, cwd, vars.HOME, vars.YMIR_STATE_DIR,
    vars.TMPDIR, socket, ...))
end

local function guard_job(job, project, work, vars, ...)
  if job.name == "real_plain_folder" then
    guard(nil, work, vars, project, path.join(project, ".ymir", "local"), ...)
    checked_dir(project)
  else
    guard(project, work, vars, ...)
  end
end

local function init_project(project, vars, prepared)
  if not prepared then
    guard(nil, project, vars)
    local init = proc.run(clean({ "/usr/bin/git", "init", "-q", "--template=" }, vars),
      { cwd = project, timeout = 10 })
    assert(init.ok, "git init: " .. tostring(init.stderr))
  end
  guard(project, project, vars)
  checked_dir(path.join(project, ".git"))
  local identity = line_of(proc.run(clean({ "/usr/bin/git", "rev-parse", "--show-toplevel" }, vars),
    { cwd = project, timeout = 10 }))
  assert(identity == project, "refuse project identity: " .. identity .. " != " .. project)
  print("private project: " .. identity)
  return project
end

-- The scripts that have a fixture builder.
local function fixture_names()
  if not fs.exists(SERVER) then
    io.stderr:write("headless: no ymir-server at " .. SERVER .. " (the fixture builders)\n")
    os.exit(2)
  end
  local vars, work = vars_of(0)
  init_project(work, vars)
  local r = proc.run(clean({ SERVER, "script", FIXTURES, "--list" }, vars),
    { timeout = FIXTURE_TIMEOUT_S, cwd = work })
  if not r.ok then
    io.stderr:write("headless: " .. FIXTURES .. " --list: " .. tostring(r.error) .. "\n"
      .. tostring(r.stderr))
    os.exit(2)
  end
  local names = {}
  for name in r.stdout:gmatch("[^\n]+") do names[name] = true end
  return names
end

-- Builds the job's fixture in its BASE: the app starts in BASE/launch with the fixture and the
-- builder's arguments. Nil and why when the builder failed.
local function build_fixture(job, index, vars, work)
  local base = child_dir(path.join(root, tostring(index)), "fixture")
  guard(work, work, vars, base)
  local r = proc.run(clean({ SERVER, "script", FIXTURES, job.name, base }, vars),
    { timeout = FIXTURE_TIMEOUT_S, cwd = work })
  if not r.ok then
    return nil, "fixture: " .. tostring(r.error) .. "\n" .. tail_of({}, r.stderr)
  end
  job.fixture = path.join(base, "fixture.jsonl")
  job.fixture_args = {}
  for a in r.stdout:gmatch("[^\n]+") do job.fixture_args[#job.fixture_args + 1] = a end
  local launch = checked_dir(path.join(base, "launch"))
  local prepared = fs.exists(path.join(launch, ".git"))
  local replies = path.join(base, "github")
  if fs.exists(replies) then
    guard(prepared and launch or nil, launch, vars, replies)
    vars.YMIR_GITHUB_FAKE = checked_dir(replies)
  end
  guard(prepared and launch or nil, launch, vars, job.fixture)
  job.project = init_project(launch, vars, prepared)
  return job.project
end

local handles = {}
local function start(job, index, vars, work)
  if VIEW_COMPARE then vars.YMIR_VIEW_COMPARE = "1" end
  local argv = { "nice", "-n", "10", gui, "--headless", job.file }
  if job.fixture then
    argv[#argv + 1] = "--fixture"
    argv[#argv + 1] = job.fixture
    for _, a in ipairs(job.fixture_args) do argv[#argv + 1] = a end
  end
  if job.name == "real_continue" or job.name == "real_new_chat" then
    argv[#argv + 1] = "-c"
  end
  if job.project then argv[#argv + 1] = job.project end
  local paths = { job.fixture }
  guard_job(job, job.project or work, work, vars, table.unpack(paths))
  local handle, err = proc.spawn(clean(argv, vars), { cwd = work })
  if not handle then
    failed = failed + 1
    print("FAIL " .. job.name .. ": did not start: " .. tostring(err))
    return false
  end
  handles[#handles + 1] = handle
  job.handle, job.lines, job.started = handle, {}, time.clock()
  return true
end

-- Reads what the job wrote so far; true when it ended (and is counted).
local function poll(job)
  for _ = 1, 1000 do
    local line = job.handle:read_line(0)
    if not line then break end
    job.lines[#job.lines + 1] = line
    if #job.lines > TAIL_LINES * 4 then table.remove(job.lines, 1) end
  end
  local exit, why = job.handle:wait(POLL_MS)
  if exit ~= nil then
    for _ = 1, 1000 do
      local line = job.handle:read_line(0)
      if not line then break end
      job.lines[#job.lines + 1] = line
    end
    finish(job, exit)
    return true
  end
  if why ~= "timeout" then
    finish(job, nil, why)
    return true
  end
  if time.clock() - job.started > TIMEOUT_S then
    job.handle:kill()
    finish(job, nil, ("timed out after %d s"):format(TIMEOUT_S))
    return true
  end
  return false
end

local function spawn_ready(argv, cwd, pattern, what)
  local h = assert(proc.spawn(argv, { cwd = cwd }))
  handles[#handles + 1] = h
  local line = h:read_line(READY_MS)
  local value = line and line:match(pattern)
  assert(value, what .. " did not start: " .. tostring(line) .. " " .. h:stderr())
  return h, value
end

local function fixture_files_host(project, work, vars)
  local listen = child_dir(child_dir(vars.YMIR_STATE_DIR, "run"), "host")
  local socket = path.join(listen, "server.sock")
  guard(project, work, vars, socket)
  local host, address = spawn_ready(clean({ SERVER, "--host", "--state", vars.YMIR_STATE_DIR,
    "--project", project }, vars), work, "^ready unix:(%S+)$", "the Files host")
  assert(address == socket, "refuse unexpected Files host socket: " .. address)
  vars.YMIR_HEADLESS_FILES = "1"
  return { host }
end

-- Give the startup check three real transcripts on one host. Each second user turn has a
-- different marker: matching a shared first turn or a sidebar title cannot pass the check.
local function continue_setup(vars, work, project, other, socket)
  local file = path.join(work, "startup.txt")
  local function launch(folder, flags, script, code)
    guard(folder, work, vars, socket, file)
    assert(fs.write(file, script))
    local argv = { "nice", "-n", "10", gui, "--headless", file }
    for _, flag in ipairs(flags) do argv[#argv + 1] = flag end
    argv[#argv + 1] = folder
    local r = proc.run(clean(argv, vars), { cwd = work, timeout = TIMEOUT_S })
    assert(r.exit == code, ("startup %s %s: exit %s, expected %d\n%s\n%s"):format(
      folder, table.concat(flags, " "), tostring(r.exit), code, r.stdout or "", r.stderr or ""))
  end
  for _, flags in ipairs({ { "-c", "--new" }, { "--new", "-c" },
      { "-c", "--session", "s_1" }, { "--session", "s_1", "-c" } }) do
    launch(project, flags, "", 2)
  end
  local function seed(folder, marker)
    -- No startup flag: real headless must still create a session, even with an existing one.
    launch(folder, {}, ('expect "=Send a prompt to start"\n' ..
      'type "Record a sample"\nkey enter\nwait "=Recorded" 20000\nidle 30000\n' ..
      'type "%s"\nkey enter\nwait "=Recorded" #2 20000\nidle 30000\n'):format(marker), 0)
  end
  seed(project, "old copper sample")
  seed(project, "new cobalt sample")
  launch(other, { "-c" }, 'expect "=Send a prompt to start"\n' ..
    'expect-not "=Recorded"\n', 0)
  seed(other, "foreign zinc sample")
  launch(project, { "--continue" }, 'expect "=new cobalt sample"\n', 0)
end

-- The host takes the closest .git entry. Git must identify this exact directory as its
-- working tree, and the marker itself must be a local directory, not a worktree pointer.

-- The real host and the fake provider for one script; they stop with the script.
local function real_setup(job, index)
  local vars, work = vars_of(index)
  local base = path.dir(work)
  local project = child_dir(base, "proj")
  if job.name == "real_plain_folder" then
    guard_job(job, project, work, vars)
    assert(not fs.exists(path.join(project, ".git")), "expected a plain project")
    assert(fs.write(path.join(project, "plain-file.txt"),
      "First line.\nSecond line.\nPlain-folder file contents.\n"))
  else
    init_project(project, vars)
  end
  local other
  if job.name == "real_continue" then
    other = init_project(child_dir(base, "other"), vars)
  end
  local listen = child_dir(child_dir(vars.YMIR_STATE_DIR, "run"), "host")
  local expected_socket = path.join(listen, "server.sock")
  local argv = { SERVER, "fake-provider" }
  assert(#job.real % 2 == 0, "expected fake-provider flag/value pairs")
  for i = 1, #job.real, 2 do
    local flag, value = job.real[i], job.real[i + 1]
    if flag == "--rules" and value == "testdata/headless/real_approval.rules" then
      rules = path.join(work, "provider.rules")
      guard(project, work, vars, rules)
      assert(fs.write(rules, assert(fs.read(path.join(FOLDER, "real_approval.rules")))))
      value = rules
    elseif job.name == "real_plain_folder" and flag == "--tool-args" and value == "plain_edit.json"
    then
      value = assert(fs.read(path.join(FOLDER, value))):gsub("[\r\n]", "")
    else
      assert(flag == "--text" or (job.name == "real_plain_folder" and
        (flag == "--tool-name" or flag == "--delay")),
        "unsupported headless fake-provider flag: " .. flag)
    end
    argv[#argv + 1], argv[#argv + 2] = flag, value
  end
  local paths = { rules }
  guard_job(job, project, work, vars, table.unpack(paths))
  local fake, url =
    spawn_ready(clean(argv, vars), work, "^listening on (%S+)$", "the fake provider")
  local digits = url:match("^http://127%.0%.0%.1:(%d+)/v1$")
  local port = digits and #digits <= 5 and tonumber(digits)
  assert(port and port >= 1 and port <= 65535, "refuse invalid loopback fake provider URL")
  vars.YMIR_PROVIDER_FAKE_URL, vars.YMIR_PROVIDER_FAKE_MODELS = url, "m"
  if job.name ~= "real_new_chat" then vars.YMIR_MODEL = "fake/m" end
  print("private provider: " .. url .. " model=fake/m")
  vars.YMIR_HEADLESS_REAL = "1"
  local host_argv = { SERVER, "--host", "--state", vars.YMIR_STATE_DIR, "--project", project }
  if other then
    host_argv[#host_argv + 1] = "--project"
    host_argv[#host_argv + 1] = other
  end
  guard_job(job, project, work, vars, expected_socket)
  if other then guard(other, work, vars, expected_socket) end
  if job.name == "real_new_chat" or job.name == "real_plain_folder" then
    local trust = proc.run(clean({ SERVER, "--trust", project }, vars),
      { cwd = work, timeout = 10 })
    assert(trust.ok, "trust the private project: " .. tostring(trust.stderr))
  end
  if job.name == "real_plugins_scope" then
    local package = path.join(path.dir(TOOLS_DIR), "examples/plugins/custom_wire_lua")
    local installed = proc.run(clean({ SERVER, "plugin", "install", package, "--state",
      vars.YMIR_STATE_DIR }, vars), { cwd = work, timeout = 30 })
    assert(installed.ok, "install the example plugin: " .. tostring(installed.stderr))
  end
  local host, socket = spawn_ready(clean(host_argv, vars), work, "^ready unix:(%S+)$", "the host")
  assert(socket == expected_socket, "refuse unexpected host socket: " .. socket)
  if other then continue_setup(vars, work, project, other, socket) end
  job.project, job.socket = project, socket
  if job.name == "real_new_chat" then
    local ok, failure = check_new_chat(job, false)
    assert(ok, failure)
  end
  return vars, work, { fake, host }
end

local function body()
  make_root() -- No nested script, including a fixture builder, runs before the guard.
  if OFFLINE then check_offline() end
  local skips = read_skips()
  local names = {}
  local named = #arg > 1
  if named then
    for i = 2, #arg do names[#names + 1] = arg[i] end
  else
    names = all_scripts()
  end
  local fixtures = REAL and {} or fixture_names()
  local queue = {}
  for _, name in ipairs(names) do
    local short, file = suite_name(name)
    if not short then
      failed = failed + 1
      print("FAIL " .. name .. ": no such script")
    else
      local real = real_args(file)
      if skips[short] and not named then
        skip(short, skips[short])
      elseif real and not REAL then
        skip(short, "a real-host script: YMIR_HEADLESS_REAL=1 runs it")
      elseif REAL and not real then
        skip(short, "not a real-host script (no `# real` first line)")
      else
        queue[#queue + 1] = { name = short, file = file, real = real,
          has_fixture = fixtures[short] }
      end
    end
  end
  local jobs_max = REAL and 1 or JOBS_MAX
  local running = {}
  local next_index = 1
  for _ = 1, #queue * (TIMEOUT_S * 1000 / POLL_MS + 10) do
    while #running < jobs_max and next_index <= #queue do
      local job = queue[next_index]
      local vars, work, extra
      local ready, why = true, nil
      if job.real then
        -- A host or provider that does not start fails this script only.
        ready, why = pcall(function() vars, work, extra = real_setup(job, next_index) end)
      else
        vars, work = vars_of(next_index)
        if job.has_fixture then
          init_project(work, vars)
          local launch, why_not = build_fixture(job, next_index, vars, work)
          ready, why, work = launch ~= nil, why_not, launch or work
          if ready and (job.name == "files_tree" or job.name == "themes_diff" or
            job.name == "files_chip" or job.name == "files_inset" or
            job.name == "files_view" or job.name == "wave1_files_btns" or job.name == "md_mermaid")
          then
            ready, why = pcall(function() extra = fixture_files_host(launch, work, vars) end)
          end
        else
          init_project(work, vars)
        end
      end
      job.extra = extra
      if not ready then
        failed = failed + 1
        print("FAIL " .. job.name .. ": " .. tostring(why))
      elseif start(job, next_index, vars, work) then
        running[#running + 1] = job
      end
      next_index = next_index + 1
    end
    if #running == 0 then break end
    local still = {}
    for _, job in ipairs(running) do
      if poll(job) then
        for _, h in ipairs(job.extra or {}) do h:kill() end
      else
        still[#still + 1] = job
      end
    end
    running = still
  end
end

local ok, err = pcall(body)
if not ok then
  failed = failed + 1
  print("FAIL setup: " .. tostring(err))
end
for _, h in ipairs(handles) do h:kill() end
if root then
  check_root() -- Refuse a replacement even at the same physical path.
  assert(fs.remove_tree(root))
end
if VIEW_COMPARE then
  local summary = "views: %d builds, %d replays, %d compares, %d mismatches"
  print(summary:format(table.unpack(view_totals)))
end
print(("headless: %d passed, %d failed, %d skipped"):format(passed, failed, skipped))
os.exit(failed == 0 and 0 or 1)
