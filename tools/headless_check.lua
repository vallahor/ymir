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
-- yet) and deletes only a root it made. YMIR_HEADLESS_ROOT=DIR names the root; else the run
-- picks a new /tmp/yhc-N.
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

local FOLDER = absolute("ui/gui/testdata/headless")
local JOBS_MAX = 4
local TIMEOUT_S = 180
local TAIL_LINES = 8
local POLL_MS = 20
local READY_MS = 10000
local REAL = env.get("YMIR_HEADLESS_REAL") == "1"
local SERVER = absolute(env.get("YMIR_SERVER") or path.join(path.dir(gui), "ymir-server"))
-- The fixture builders (`tools/headless_fixture.lua`): a script with one starts in its
-- BASE/launch with `--fixture BASE/fixture.jsonl`.
local FIXTURES = absolute("tools/headless_fixture.lua")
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

local PATH = env.get("PATH") or "/usr/bin:/bin"
-- The run's root: nil until the run made it. Only a root the run made is deleted.
local root = nil
local ROOT_TRIES_MAX = 16

-- Makes the run's private root. `mkdir` without -p fails when the folder exists, so two runs
-- never share a root and a folder made by another never becomes this run's root.
local function make_root()
  local wanted = env.get("YMIR_HEADLESS_ROOT")
  if wanted and wanted ~= "" then
    local r = proc.run({ "mkdir", "-m", "700", absolute(wanted) }, { timeout = 10 })
    if not r.ok then
      error("the root " .. wanted .. " exists or cannot be made: " .. tostring(r.stderr))
    end
    root = absolute(wanted)
    return
  end
  math.randomseed(math.floor(time.now() * 1000000) % 1000000007, math.floor(time.clock() * 1000000))
  for _ = 1, ROOT_TRIES_MAX do
    local candidate = ("/tmp/yhc-%d"):format(math.random(1, 999999999))
    local r = proc.run({ "mkdir", "-m", "700", candidate }, { timeout = 10 })
    if r.ok then
      root = candidate
      return
    end
  end
  error(("no new root in /tmp after %d tries"):format(ROOT_TRIES_MAX))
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

-- A clean environment: only these variables.
local function clean(argv, vars)
  local out = { "env", "-i", "PATH=" .. PATH }
  for _, name in ipairs({ "HOME", "TMPDIR", "YMIR_STATE_DIR", "YMIR_PROVIDER_FAKE_URL",
    "YMIR_PROVIDER_FAKE_MODELS", "YMIR_MODEL", "YMIR_HEADLESS_REAL" }) do
    if vars[name] then out[#out + 1] = name .. "=" .. vars[name] end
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

local function finish(job, exit, why)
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
  local base = path.join(root, tostring(index))
  local vars = { HOME = path.join(base, "home"), YMIR_STATE_DIR = path.join(base, "state"),
    TMPDIR = path.join(base, "tmp") .. "/" }
  for _, dir in ipairs({ vars.HOME, vars.YMIR_STATE_DIR, vars.TMPDIR, path.join(base, "work") }) do
    assert(fs.mkdir(dir))
  end
  return vars, path.join(base, "work")
end

-- The scripts that have a fixture builder.
local function fixture_names()
  if not fs.exists(SERVER) then
    io.stderr:write("headless: no ymir-server at " .. SERVER .. " (the fixture builders)\n")
    os.exit(2)
  end
  local r = proc.run({ SERVER, "script", FIXTURES, "--list" }, { timeout = FIXTURE_TIMEOUT_S })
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
local function build_fixture(job, index, vars)
  local base = path.join(root, tostring(index))
  local r = proc.run({ SERVER, "script", FIXTURES, job.name, base },
    { timeout = FIXTURE_TIMEOUT_S, env = { HOME = vars.HOME } })
  if not r.ok then
    return nil, "fixture: " .. tostring(r.error) .. "\n" .. tail_of({}, r.stderr)
  end
  job.fixture = path.join(base, "fixture.jsonl")
  job.fixture_args = {}
  for a in r.stdout:gmatch("[^\n]+") do job.fixture_args[#job.fixture_args + 1] = a end
  job.project = path.join(base, "launch")
  return job.project
end

local function start(job, index, vars, work)
  local argv = { "nice", "-n", "10", gui, "--headless", job.file }
  if job.fixture then
    argv[#argv + 1] = "--fixture"
    argv[#argv + 1] = job.fixture
    for _, a in ipairs(job.fixture_args) do argv[#argv + 1] = a end
  end
  if job.name == "real_continue" then argv[#argv + 1] = "-c" end
  if job.project then argv[#argv + 1] = job.project end
  local handle, err = proc.spawn(clean(argv, vars), { cwd = work })
  if not handle then
    failed = failed + 1
    print("FAIL " .. job.name .. ": did not start: " .. tostring(err))
    return false
  end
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

local handles = {}
local function spawn_ready(argv, cwd, pattern, what)
  local h = assert(proc.spawn(argv, { cwd = cwd }))
  handles[#handles + 1] = h
  local line = h:read_line(READY_MS)
  local value = line and line:match(pattern)
  assert(value, what .. " did not start: " .. tostring(line) .. " " .. h:stderr())
  return h, value
end

-- Give the startup check three real transcripts on one host. Each second user turn has a
-- different marker: matching a shared first turn or a sidebar title cannot pass the check.
local function continue_setup(vars, work, project, other)
  local file = path.join(work, "startup.txt")
  local function launch(folder, flags, script, code)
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
  launch(other, { "-c" }, 'expect "=Open a session, or press n for a new one"\n' ..
    'expect-not "=Recorded"\n', 0)
  seed(other, "foreign zinc sample")
  launch(project, { "--continue" }, 'expect "=new cobalt sample"\n', 0)
end

-- The real host and the fake provider for one script; they stop with the script.
local function real_setup(job, index)
  local vars, work = vars_of(index)
  local project = path.join(root, tostring(index), "proj")
  assert(fs.mkdir(project))
  local argv = { SERVER, "fake-provider" }
  for _, a in ipairs(job.real) do argv[#argv + 1] = a end
  local fake, url =
    spawn_ready(clean(argv, vars), work, "^listening on (%S+)$", "the fake provider")
  vars.YMIR_PROVIDER_FAKE_URL, vars.YMIR_PROVIDER_FAKE_MODELS, vars.YMIR_MODEL = url, "m", "fake/m"
  vars.YMIR_HEADLESS_REAL = "1"
  local host_argv = { SERVER, "--host", "--state", vars.YMIR_STATE_DIR, "--project", project }
  local other
  if job.name == "real_continue" then
    other = path.join(root, tostring(index), "other")
    assert(fs.mkdir(other))
    host_argv[#host_argv + 1] = "--project"
    host_argv[#host_argv + 1] = other
  end
  local host = spawn_ready(clean(host_argv, vars), work, "^ready unix:(%S+)$", "the host")
  if other then continue_setup(vars, work, project, other) end
  job.project = project
  return vars, work, { fake, host }
end

local function body()
  local skips = read_skips()
  local names = {}
  local named = #arg > 1
  if named then
    for i = 2, #arg do names[#names + 1] = arg[i] end
  else
    names = all_scripts()
  end
  local fixtures = fixture_names()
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
  make_root()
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
          local launch, why_not = build_fixture(job, next_index, vars)
          ready, why, work = launch ~= nil, why_not, launch or work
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
if root then fs.remove_tree(root) end
print(("headless: %d passed, %d failed, %d skipped"):format(passed, failed, skipped))
os.exit(failed == 0 and 0 or 1)
