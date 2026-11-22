-- The smoke run: ymir in a project that is not ymir's own, as a new user starts it.
--
--   ymir-server script tools/smoke.lua BIN [TUI]
--
-- BIN is the ymir-server binary under test; TUI is the ymir-tui binary (default: next to BIN). The script makes a
-- throwaway project under a short private root in /tmp: not git, no .ymir, no AGENTS.md, a few Python files. It
-- starts `BIN fake-provider` and a host with a private HOME and state folder, and drives one-shot runs of
-- `TUI -p` against them. Nothing of the user's ~/.ymir is read or written: the host and the client start with a
-- clean environment (`env -i`), so no YMIR_* variable of the caller reaches them.
--
-- Checks: the usage exit code (2); a run whose fake model calls codemode once to read a file, edit a file and run a
-- bash command, then answers (exit 0, the file changed on disk, the tool output, the result object); a run whose
-- provider is gone (exit 1, an error result). The TUI screen needs a pseudo terminal, which the script library does
-- not give: that check is printed as skipped. Prints `ok NAME`, `FAIL NAME: why` or `skip NAME: why` per check
-- and a summary. Exit 0 when no check failed, 1 when one failed, 2 on a usage error. The root, the host and the
-- fake provider go away also when a check fails.

local bin, tui = arg[1], arg[2]
if not bin then
  io.stderr:write("usage: ymir-server script tools/smoke.lua BIN [TUI]\n")
  os.exit(2)
end
local function absolute(p)
  if p:sub(1, 1) == "/" or p:find("^%a:") then return p end
  return path.join(fs.cwd(), p)
end
bin = absolute(bin)
tui = absolute(tui or path.join(path.dir(bin), "ymir-tui"))

local RUN_SECONDS = 120
local READY_MS = 10000

local passed, failed, skipped = 0, 0, 0
local function check(name, ok, why)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. ": " .. tostring(why))
  end
end
local function skip(name, why)
  skipped = skipped + 1
  print("skip " .. name .. ": " .. why)
end
local function summary()
  print(("smoke: %d passed, %d failed, %d skipped"):format(passed, failed, skipped))
end

if path.sep == "\\" then
  -- The host and ymir-tui are POSIX only for now (build.zig builds no ymir-tui for Windows).
  skip("all", "the host and ymir-tui do not run on Windows yet")
  summary()
  os.exit(0)
end
if not fs.exists(tui) then
  io.stderr:write("smoke: no ymir-tui at " .. tui .. "\n")
  os.exit(2)
end

-- A short root: the host socket path has about 100 bytes at most.
local root = ("/tmp/ysm-%d"):format(math.floor(time.now() * 1000) % 1000000000)
local home = path.join(root, "home")
local state = path.join(root, "state")
local project = path.join(root, "proj")

-- The project: a small Python program.
local FILES = {
  ["greet.py"] = "GREETING = 'hello'\n\n\ndef greet(name):\n    return f'{GREETING}, {name}'\n",
  ["main.py"] = "from greet import greet\n\nprint(greet('world'))\n",
  ["README.txt"] = "A small Python program.\n",
}

-- The fake model's one tool call: a codemode script that reads, edits and runs a command. Its markers are built
-- by concatenation, so the call's own arguments do not hold them and only the tool output can.
local MODEL_SCRIPT = [=[
local r = tools.read{path="greet.py"}
if tostring(r):find("GREETING", 1, true) then text("READ-" .. "OK") end
tools.edit{path="greet.py", oldText=[[GREETING = 'hello']], newText=[[GREETING = 'hello, smoke']]}
text(tools.bash{command="echo BASH-$((6*7))"})
]=]
local ANSWER = "SMOKE-DONE"

-- A clean environment for a program: only these variables.
local function clean(argv, vars)
  local out = { "env", "-i", "PATH=" .. (env.get("PATH") or "/usr/bin:/bin") }
  for _, name in ipairs({ "HOME", "TMPDIR", "YMIR_STATE_DIR", "YMIR_PROVIDER_FAKE_URL", "YMIR_PROVIDER_FAKE_MODELS",
    "YMIR_MODEL", "YMIR_TOOLS" }) do
    if vars[name] then out[#out + 1] = name .. "=" .. vars[name] end
  end
  for _, a in ipairs(argv) do out[#out + 1] = a end
  return out
end

local handles = {}
local function spawn_ready(argv, pattern, what)
  local h = assert(proc.spawn(argv, { cwd = root }))
  handles[#handles + 1] = h
  local line = h:read_line(READY_MS)
  local value = line and line:match(pattern)
  assert(value, what .. " did not start: " .. tostring(line) .. " " .. h:stderr())
  return h, value
end

-- The result object: the last line of the output that decodes as one.
local function result_of(stdout)
  local last
  for line in (stdout or ""):gmatch("[^\n]+") do
    local ok, value = pcall(json.decode, line)
    if ok and type(value) == "table" and value.type == "result" then last = value end
  end
  return last
end

-- The tool items of a stream-json output, for a failure's reason.
local function tool_output(stdout)
  local lines = {}
  for line in stdout:gmatch("[^\n]+") do
    if line:find("item.completed", 1, true) and line:find("tool", 1, true) and #lines < 4 then
      lines[#lines + 1] = line:sub(1, 600)
    end
  end
  return #lines == 0 and "no tool item" or table.concat(lines, "\n")
end

local function tui_run(vars, args)
  local argv = { tui }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return proc.run(clean(argv, vars), { cwd = project, timeout = RUN_SECONDS })
end

local function exit_of(r)
  if r.exit ~= nil then return r.exit end
  return tostring(r.error) .. (r.timed_out and " (timed out)" or "")
end

local function body()
  for _, dir in ipairs({ home, state, project, path.join(root, "tmp") }) do assert(fs.mkdir(dir)) end
  for name, text in pairs(FILES) do assert(fs.write(path.join(project, name), text)) end
  local entries = assert(fs.list(project))
  local marks = {}
  for _, name in ipairs({ ".git", ".ymir", "AGENTS.md" }) do
    if fs.exists(path.join(project, name)) then marks[#marks + 1] = name end
  end
  check("project: not git, no .ymir, no AGENTS.md", #marks == 0, "found " .. table.concat(marks, " "))

  local vars = { HOME = home, TMPDIR = path.join(root, "tmp"), YMIR_STATE_DIR = state }
  local usage = tui_run(vars, { "-p" })
  check("usage: -p without a prompt exits 2", usage.exit == 2, "exit " .. exit_of(usage))

  local fake, url = spawn_ready(clean({ bin, "fake-provider", "--tool", MODEL_SCRIPT, "--tool-name", "codemode",
    "--tool-arg", "code", "--text", ANSWER }, vars), "^listening on (%S+)$", "the fake provider")
  vars.YMIR_PROVIDER_FAKE_URL, vars.YMIR_PROVIDER_FAKE_MODELS = url, "m"
  vars.YMIR_MODEL, vars.YMIR_TOOLS = "fake/m", "all"
  local _, socket = spawn_ready(clean({ bin, "--host", "--state", state, "--project", project }, vars),
    "^ready unix:(%S+)$", "the host")
  check("host: listens where ymir-tui looks", socket:find(path.join(state, "run", "host"), 1, true), socket)

  local prompt = "Read greet.py, change the greeting, run a command and answer."
  local started = time.clock()
  local r = tui_run(vars, { "-p", prompt, "--output-format", "stream-json", "--mode", "auto", project })
  local ms = (time.clock() - started) * 1000
  local out = r.stdout or ""
  check("run: exit 0", r.exit == 0, ("exit %s: %s"):format(exit_of(r), (r.stderr or ""):sub(1, 400)))
  check("read: the tool output has the file's text", out:find("READ-OK", 1, true), "no READ-OK in " .. tool_output(out))
  local edited = fs.read(path.join(project, "greet.py")) or ""
  check("edit: greet.py changed on disk", edited:find("GREETING = 'hello, smoke'", 1, true), edited)
  check("bash: the tool output has the command's output", out:find("BASH-42", 1, true),
    "no BASH-42 in " .. tool_output(out))
  local result = result_of(out)
  local why
  if not result then
    why = "no result object"
  elseif result.status ~= "completed" or result.is_error ~= false then
    why = ("status %s, is_error %s, error %s"):format(tostring(result.status), tostring(result.is_error),
      tostring(result.error))
  elseif result.result ~= ANSWER then
    why = "answer " .. tostring(result.result)
  elseif type(result.session_id) ~= "string" or result.session_id == "" then
    why = "no session_id"
  elseif not (type(result.turns) == "number" and result.turns >= 1) then
    why = "turns " .. tostring(result.turns)
  elseif not (type(result.tokens) == "number" and result.tokens > 0) then
    why = "tokens " .. tostring(result.tokens)
  end
  check("answer: the result object", why == nil, why)
  print(("run: prompt to result %.0f ms"):format(ms))

  -- The provider goes away: the next turn fails, and the run says so.
  fake:kill()
  local gone = tui_run(vars, { "-p", "say hi", "--output-format", "json", project })
  check("failed turn: exit 1", gone.exit == 1, "exit " .. exit_of(gone))
  local failure = result_of(gone.stdout)
  if not failure then
    why = "no result object: " .. (gone.stdout or ""):sub(1, 400)
  elseif failure.is_error ~= true or type(failure.error) ~= "string" or failure.error == "" then
    why = ("is_error %s, error %s"):format(tostring(failure.is_error), tostring(failure.error))
  else
    why = nil
  end
  check("failed turn: an error result", why == nil, why)
  if failure then print("failed turn: " .. tostring(failure.error):sub(1, 200)) end

  local added = {}
  for _, name in ipairs(assert(fs.list(project))) do
    local known = false
    for _, e in ipairs(entries) do known = known or e == name end
    if not known then added[#added + 1] = name end
  end
  print("note: the runs added to the project: " .. (#added == 0 and "nothing" or table.concat(added, " ")))
end

local ok, err = pcall(body)
if not ok then check("setup", false, err) end
skip("tui", "the script library has no pseudo terminal (proc.spawn gives pipes); "
  .. "the TUI tests in ui/tui cover the screen")
for _, h in ipairs(handles) do h:kill() end
fs.remove_tree(root)
summary()
os.exit(failed == 0 and 0 or 1)
