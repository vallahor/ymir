-- The smoke run: ymir in a project that is not ymir's own, as a new user starts it.
--
--   ymir-server script tools/smoke.lua BIN [TUI [GUI]]
-- Optionally set YMIR_SMOKE_ROOT to an empty, private /tmp/yh.XXXXXXXX directory.
-- On Windows, set YMIR_SMOKE_ROOT to a fresh absolute folder. The wire smoke keeps its logs.
-- On Linux, set YMIR_SMOKE_WIRE=1 and YMIR_SMOKE_ROOT to a fresh /tmp/yh.XXXXXXXX path
-- to run the wire smoke without a TUI. Use a throwaway container for its private state.
--
-- BIN is ymir-server; TUI is ymir-tui and GUI is ymir (both default to binaries next to BIN).
-- With a print-only ymir, the window checks skip. The script makes private Git and non-Git
-- projects with Python files, no .ymir and no AGENTS.md. The fake provider has no prices;
-- the one-shot Zig tests cover exit 3 (cost cap). The script
-- starts `BIN fake-provider` and a host with a private HOME and state folder, and drives one-shot runs of
-- `TUI -p` against them. Nothing of the user's ~/.ymir is read or written: the host and the client start with a
-- clean environment (`env -i`), so no YMIR_* variable of the caller reaches them.
--
-- Checks: the usage exit code (2); a run whose fake model calls codemode once to read a file, edit a file and run a
-- bash command, then answers (exit 0, the file changed on disk, the tool output, the result object); a run whose
-- provider is gone (exit 1, an error result); ymir-tui in a pseudo terminal of 120 by 40 (`pty.spawn`), driven by keys:
-- send a prompt, then show the reply, a compact tool row and an idle footer. Ctrl+C exits 0 and
-- restores the terminal. With YMIR_SMOKE_CAPTURE=1, print the screen between capture markers.
-- The GUI with SDL's dummy video driver (no display): the gallery and the app
-- screen on the same host draw 3 frames each and exit 0 within 2 s; offscreen captures of the gallery and the app
-- screen equal the goldens in ui/gui/testdata (run the script from the repository root), and the ymui conformance
-- script on the real renderer gives the cell trace. Prints `ok NAME`, `FAIL NAME: why` or `skip NAME: why` per check
-- and a summary. Exit 0 when no check failed, 1 when one failed, 2 on a usage error. The root, the host and the
-- fake provider go away also when a check fails. The caller keeps the empty YMIR_SMOKE_ROOT.

local bin, tui, gui = arg[1], arg[2], arg[3]
if not bin then
  io.stderr:write("usage: ymir-server script tools/smoke.lua BIN [TUI [GUI]]\n")
  os.exit(2)
end
local function absolute(p)
  if p:sub(1, 1) == "/" or p:find("^%a:") then return p end
  return path.join(fs.cwd(), p)
end
bin = absolute(bin)
tui = absolute(tui or path.join(path.dir(bin), "ymir-tui"))
gui = absolute(gui or path.join(path.dir(bin), "ymir"))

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

local windows = path.sep == "\\"
local linux_wire = false
if not windows and env.get("YMIR_SMOKE_WIRE") == "1" then
  local uname = proc.run({ "/bin/uname", "-s" }, { timeout = 10 })
  linux_wire = uname.ok and uname.stdout == "Linux\n"
end
if windows or linux_wire then
  -- Windows has no TUI. Linux containers can opt in to the same wire checks.
  -- no reference test: a0301b53d src/platform/local_ipc/socket_windows.odin is a stub.
  local root = assert(env.get("YMIR_SMOKE_ROOT"), "set YMIR_SMOKE_ROOT to a fresh folder")
  if windows then
    assert(root:match("^%a:[/\\]"), "YMIR_SMOKE_ROOT must be absolute")
    assert(not fs.exists(root), "YMIR_SMOKE_ROOT must not exist")
  else
    assert(root:match("^/tmp/yh%.%w%w%w%w%w%w%w%w$"), "refuse YMIR_SMOKE_ROOT: " .. root)
    assert(safe_root.check(root, nil))
    local made = proc.run({ "/bin/mkdir", "-m", "700", root }, { timeout = 10 })
    assert(made.ok, "refuse existing or unavailable wire smoke root: " .. root)
  end
  local home = path.join(root, "home")
  local temp = path.join(root, "tmp")
  local state = path.join(root, "state")
  local project = path.join(root, "project")
  for _, dir in ipairs({ home, temp, state, project }) do assert(fs.mkdir(dir)) end
  local env_vars = {
    HOME = home, USERPROFILE = home, LOCALAPPDATA = home, APPDATA = home,
    TEMP = temp, TMP = temp, TMPDIR = temp, YMIR_STATE_DIR = state,
    YMIR_PROC_OWNER = "", YMIR_PROC_HARNESS = "",
  }
  local function spawn_wire(argv)
    if windows then return proc.spawn(argv, { env = env_vars, cwd = project }) end
    local clean_argv = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin" }
    for name, value in pairs(env_vars) do clean_argv[#clean_argv + 1] = name .. "=" .. value end
    for _, value in ipairs(argv) do clean_argv[#clean_argv + 1] = value end
    return proc.spawn(clean_argv, { cwd = project })
  end
  local answer = "WINDOWS-SMOKE-ANSWER"
  local code = [==[text("WIN-SMOKE-" .. (6 * 7))]==]
  local marker = "WIN-SMOKE-42"
  local shell = windows and env.get("YMIR_SMOKE_SHELL") or nil
  if shell then
    -- The VM has no OS sandbox. Keep this setting in the smoke's private state only.
    assert(fs.write(path.join(state, "settings.json"), [[{"sandbox":"off"}]]))
  end
  local shell_commands = {
    ["Write-Output PS-SMOKE-7"] = true,
    ["cmd.exe /d /c exit 7; exit $LASTEXITCODE"] = true,
  }
  if shell == "powershell" then
    marker = "PS-SMOKE-7"
    code = [==[
local r = tools.powershell({command="Write-Output PS-SMOKE-7"},{structured=true})
assert(r.exit == 0 and r.text:find("PS-SMOKE-7",1,true), r.text)
text("PS-SMOKE-7")
text("PowerShell success exit " .. r.exit)
local bad = tools.powershell({command="cmd.exe /d /c exit 7; exit $LASTEXITCODE"},
  {structured=true,expect="fail"})
assert(bad.exit == 7, bad.text)
text("PowerShell native exit " .. bad.exit)
]==]
  elseif shell == "bash" then
    marker = "BASH-SMOKE-7"
    code = [==[
local r = tools.bash({command="echo BASH-SMOKE-7"},{structured=true})
assert(r.exit == 0 and r.text:find("BASH-SMOKE-7",1,true), r.text)
text("BASH-SMOKE-7")
text("Git Bash exit " .. r.exit)
]==]
  else
    assert(not shell, "YMIR_SMOKE_SHELL must be powershell or bash")
  end
  local fake = assert(spawn_wire({
    bin, "fake-provider", "--tool", code, "--tool-name", "codemode",
    "--tool-arg", "code", "--text", answer,
  }))
  local host, connection
  local ok, why = pcall(function()
    local ready_line = fake:read_line(READY_MS) or ""
    local url = ready_line:match("^listening on (http://127%.0%.0%.1:%d+/v1)$")
    assert(url, "fake provider readiness: " .. fake:stderr())
    env_vars.YMIR_PROVIDER_FAKE_URL, env_vars.YMIR_PROVIDER_FAKE_MODELS = url, "m"
    env_vars.YMIR_MODEL, env_vars.YMIR_TOOLS = "fake/m", "codemode"
    env_vars.YMIR_PROC_HARNESS = tostring(fake.pid)
    host = assert(spawn_wire({bin, "--host", "--state", state, "--project", project}))
    local ready = host:read_line(READY_MS)
    local scheme = windows and "pipe" or "unix"
    local endpoint = ready and ready:match("^ready " .. scheme .. ":(.+)$")
    assert(endpoint, "host readiness: " .. tostring(ready) .. " " .. host:stderr())
    if linux_wire then
      local expected = path.join(state, "run", "host", "server.sock")
      assert(endpoint == expected, "refuse host socket: " .. endpoint)
    end
    print(ready)
    connection = assert(sock.connect(endpoint))
    local id, tool, answered, completed = 0, false, false, false
    local function send(message)
      message.jsonrpc = "2.0"
      assert(connection:send(json.encode(message)))
    end
    local function receive()
      local line, problem = connection:recv(READY_MS)
      assert(line, "wire receive: " .. tostring(problem))
      local message = json.decode(line)
      if message.method == "request/approval" and shell == "powershell" then
        local card = message.params
        assert(shell_commands[card.message], "unexpected approval: " .. line)
        print(line)
        send({ id = message.id, result = { decision = "once" } })
      elseif message.method == "event" then
        local event = message.params
        local data = event.data
        if event.type == "item.completed" and data.kind == "tool_call" and
            data.data.tool == "codemode" then
          tool = data.status == "completed" and
            data.data.output:match("^[^\n]+") == marker
        end
        if event.type == "item.completed" or event.type == "turn.completed" then
          print(line)
        end
        if event.type == "item.completed" and data.kind == "agent_message" and
            data.data.text == answer then answered = true end
        if event.type == "turn.completed" then
          assert(data.status == "completed", "turn failed: " .. line)
          completed = true
        end
      end
      return message
    end
    local function call(method, params)
      id = id + 1
      send({ id = id, method = method, params = params })
      for _ = 1, 512 do
        local reply = receive()
        if reply.id == id then
          return assert(reply.result, method .. ": " .. json.encode(reply.error or reply))
        end
      end
      error(method .. ": no reply")
    end
    local function initialize()
      call("initialize", { protocol_version = 1, client_info = { name = "smoke", version = "0" } })
      send({ method = "initialized" })
    end
    initialize()
    local session = call("session/create", { root = project }).session
    if type(session) == "table" then session = session.id end
    assert(type(session) == "string" and #session > 0, "no session id")
    print("ok   wire session " .. session)
    call("session/subscribe", { session = session, after_seq = 0 })
    call("turn/start", { session = session, input = { text = "Run the smoke tool and answer." } })
    for _ = 1, 512 do
      if completed then break end
      receive()
    end
    assert(completed, "no completed turn")
    assert(tool, "no codemode result " .. marker)
    assert(answered, "no assistant answer " .. answer)
    print("ok   codemode " .. marker .. "; answer " .. answer)
    connection:close()
    connection = assert(sock.connect(endpoint))
    initialize()
    print("ok   wire reconnect")
    fake:kill()
    local exit, problem = host:wait(READY_MS)
    assert(exit == 0, "host stop: " .. tostring(exit or problem) .. " " .. host:stderr())
    print("ok   host exit 0")
  end)
  if connection then connection:close() end
  if host then host:kill() end
  fake:kill()
  if not ok then
    print("FAIL " .. (windows and "Windows" or "Linux") .. " wire smoke: " .. tostring(why))
  end
  os.exit(ok and 0 or 1)
end
local root, home, state, project
local container, container_id, root_id, uid, system
local PATH = "/usr/bin:/bin"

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
-- The answer is wider than the timeline: the screen flow sees its last word only when the line wraps.
local ANSWER = "SMOKE-DONE " .. string.rep("the reply is long, so the timeline wraps it at the pane width; ", 4)
  .. "SMOKE-END"

-- A clean environment for a program: only these variables.
local function clean(argv, vars)
  local out = { "/usr/bin/env", "-i", "PATH=" .. PATH, "GIT_CONFIG_NOSYSTEM=1",
    "YMIR_PROC_HARNESS=" .. assert(safe_root.harness()) }
  for _, name in ipairs({ "HOME", "TMPDIR", "YMIR_STATE_DIR", "YMIR_PROVIDER_FAKE_URL", "YMIR_PROVIDER_FAKE_MODELS",
    "YMIR_MODEL", "YMIR_TOOLS", "SDL_VIDEODRIVER" }) do
    if vars[name] then out[#out + 1] = name .. "=" .. vars[name] end
  end
  for _, a in ipairs(argv) do out[#out + 1] = a end
  return out
end

-- A failed lookup must not turn into an empty path or a missed checkout marker.
local function line_of(argv, dir, vars)
  local r = proc.run(clean(argv, vars or {}), { cwd = dir, timeout = 10 })
  assert(r.ok and not r.truncated, "cannot verify path: " .. tostring(r.stderr))
  return assert(r.stdout:match("^([^\r\n]+)\n$"), "expected one output line")
end

local function physical(dir)
  return line_of({ "/bin/pwd", "-P" }, dir)
end

local function outside_checkout(dir)
  for _ = 1, 256 do
    assert(dir:lower() ~= "/users/vallahor/projects", "refuse project subtree: " .. dir)
    for _, name in ipairs(assert(fs.list(dir))) do
      assert(name:lower() ~= ".git", "refuse checkout ancestor: " .. dir)
    end
    if dir == "/" then return end
    dir = path.dir(dir)
  end
  error("too many root ancestors")
end

-- Keep the device and inode as well as the physical name. Never remove a replacement tree.
local function private_id(dir)
  assert(physical(dir) == dir, "refuse redirected directory: " .. dir)
  local stat = system == "Darwin" and { "/usr/bin/stat", "-f", "%d:%i:%u:%Lp", dir }
    or { "/usr/bin/stat", "-c", "%d:%i:%u:%a", dir }
  local id = line_of(stat)
  local owner, mode = id:match("^%d+:%d+:(%d+):(%d+)$")
  assert(owner == uid and mode == "700", "refuse non-private directory: " .. dir)
  return id
end

local function verify_owned()
  outside_checkout(root)
  assert(safe_root.check(root, nil))
  if container then
    assert(private_id(container) == container_id, "refuse changed YMIR_SMOKE_ROOT")
  end
  assert(private_id(root) == root_id, "refuse changed smoke directory")
end

local function mkdir(dir)
  assert(safe_root.check(root or container, nil, dir))
  local r = proc.run(clean({ "/bin/mkdir", "-m", "700", dir }, {}), { timeout = 10 })
  assert(r.ok and physical(dir) == dir, "refuse existing or redirected directory: " .. dir)
  return dir
end

local function claim_root()
  local wanted = env.get("YMIR_SMOKE_ROOT")
  if not wanted then
    uid = line_of({ "/usr/bin/id", "-u" })
    system = line_of({ "/usr/bin/uname", "-s" })
    root = assert(safe_root.new())
    root_id = private_id(root)
    assert(fs.exists(tui), "no ymir-tui at " .. tui)
    print("private smoke root: " .. root)
    return
  end
  local name = wanted:match("^/tmp/(yh%.%w%w%w%w%w%w%w%w)$")
    or wanted:match("^/private/tmp/(yh%.%w%w%w%w%w%w%w%w)$")
  local generated = wanted:match("^/tmp/(yr_%x+)$") or wanted:match("^/private/tmp/(yr_%x+)$")
  name = name or (generated and #generated == 19 and generated)
  assert(name, "refuse YMIR_SMOKE_ROOT: " .. wanted)
  assert(safe_root.check(wanted, nil))
  local temp = physical("/tmp")
  assert(temp == "/tmp" or temp == "/private/tmp", "refuse redirected /tmp")
  container = path.join(temp, name)
  assert(safe_root.check(container, nil))
  assert(physical(wanted) == container, "refuse redirected YMIR_SMOKE_ROOT")
  outside_checkout(container)
  uid = line_of({ "/usr/bin/id", "-u" })
  system = line_of({ "/usr/bin/uname", "-s" })
  container_id = private_id(container)
  assert(#assert(fs.list(container)) == 0, "refuse nonempty YMIR_SMOKE_ROOT")
  assert(fs.exists(tui), "no ymir-tui at " .. tui)
  -- Only this exclusive child is ours. The input itself is never a cleanup target.
  assert(safe_root.check(path.join(container, "smoke"), nil))
  root = mkdir(path.join(container, "smoke"))
  root_id = private_id(root)
  verify_owned()
  print("private smoke root: " .. root)
end

local socket_path
local function guard(repo, vars, cwd, ...)
  assert(safe_root.check(root, repo, cwd, vars.HOME, vars.TMPDIR,
    vars.YMIR_STATE_DIR, socket_path, ...))
end

local handles = {}
local function spawn_ready(argv, vars, pattern, what)
  guard(project, vars, project)
  local h = assert(proc.spawn(argv, { cwd = project }))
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

local function client_run(binary, vars, args, cwd)
  local argv = { binary }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  guard(project, vars, cwd)
  return proc.run(clean(argv, vars), { cwd = cwd, timeout = RUN_SECONDS })
end

local function tui_run(vars, args)
  return client_run(tui, vars, args, project)
end

local function exit_of(r)
  if r.exit ~= nil then return r.exit end
  return tostring(r.error) .. (r.timed_out and " (timed out)" or "")
end

-- Drive ymir-tui on the same host in a pseudo terminal. The fake model calls read directly,
-- so the compact tool line names the file.
local SCREEN_MS = 10000
local function tui_screen(vars)
  guard(project, vars, project)
  local h, err = pty.spawn(clean({ "TERM=xterm-256color", tui }, vars), {
    cols = 120,
    rows = 40,
    cwd = project,
  })
  if not h then return check("tui: starts in a pseudo terminal", false, err) end
  local function shot() return "\n" .. h:screen() end
  local function wait_for(name, text)
    local ok, why = h:wait_for(text, SCREEN_MS)
    check(name, ok, tostring(why) .. ": no " .. text .. " on the screen:" .. shot())
    return ok
  end
  local started = time.clock()
  if not wait_for("tui: the prompt and idle footer show", "| idle") then return h:kill() end
  h:send("/new\r")
  local empty, why = h:wait_gone("SMOKE-DONE", SCREEN_MS)
  check("tui: /new opens an empty chat", empty, tostring(why) .. shot())
  if not empty then return h:kill() end
  h:send("/settings\r")
  if not wait_for("tui: /settings opens", "Settings / Model") then return h:kill() end
  h:send("\t\t\x1b[A\x1b[A\x1b[A\x1b[B\x1b[B\r")
  if not wait_for("tui: settings set access mode", "| auto |") then return h:kill() end
  local prompt = "Read the greeting from the screen."
  h:send(prompt)
  if not wait_for("tui: the prompt accepts text", "> " .. prompt) then return h:kill() end
  h:send("\r")
  if not wait_for("tui: the chat shows the sent prompt", "You: " .. prompt) then return h:kill() end
  wait_for("tui: the read tool line shows the file", "✓ read greet.py")
  wait_for("tui: the assistant reply shows", "Assistant: SMOKE-DONE")
  wait_for("tui: the end of the long reply shows", "SMOKE-END")
  wait_for("tui: the turn ends", "| idle")
  if env.get("YMIR_SMOKE_CAPTURE") == "1" then
    print("BEGIN TUI SCREEN\n" .. h:screen() .. "\nEND TUI SCREEN")
  end
  h:send("\x03")
  local code, how = h:wait(SCREEN_MS)
  check("tui: Ctrl+C exits 0", code == 0, tostring(code) .. " " .. tostring(how) .. shot())
  local restored, left = h:restored()
  check("tui: the terminal is restored", restored, tostring(left) .. shot())
  print(("tui: start to exit %.0f ms"):format((time.clock() - started) * 1000))
  h:kill()
end

-- The GUI with no display: SDL's dummy video driver has a software renderer and no window on the screen.
local GUI_MS = 2000
-- The golden captures and the app screen's fixture, in the repository (the working folder of the run).
local GOLDENS = path.join(fs.cwd(), "ui", "gui", "testdata")

-- The gallery and the app screen (from a fixture, no host) drawn offscreen at 1280x800, scale 1 and 2, must equal
-- their golden captures pixel for pixel; the gallery script on the real renderer must give the cell trace.
local function gui_captures(gui_vars)
  if not fs.exists(GOLDENS) then return skip("gui: captures", "no goldens at " .. GOLDENS) end
  local function run(args, output)
    local argv = { gui }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    if output then guard(project, gui_vars, root, output)
    else guard(project, gui_vars, root) end
    return proc.run(clean(argv, gui_vars), { cwd = root, timeout = RUN_SECONDS })
  end
  for _, screen in ipairs({ "gallery", "app" }) do
    for _, scale in ipairs({ "1", "2" }) do
      local name = ("%s_1280x800_s%s.png"):format(screen, scale)
      local out = path.join(root, name)
      local args = screen == "gallery" and { "--gallery" } or { "--fixture", path.join(GOLDENS, "app_fixture.json") }
      for _, a in ipairs({ "--capture", out, "--size", "1280x800", "--scale", scale }) do args[#args + 1] = a end
      local r = run(args, out)
      if r.exit ~= 0 then
        check("gui: capture " .. name, false, ("exit %s: %s"):format(exit_of(r), (r.stderr or ""):sub(1, 400)))
      else
        local diff = path.join(root, "diff_" .. name)
        guard(project, gui_vars, root, out, diff)
        local d = run({ "--diff", path.join(GOLDENS, name), out, "--out", diff }, diff)
        check("gui: capture " .. name .. " equals its golden", d.exit == 0,
          ("exit %s: %s%s"):format(exit_of(d), d.stdout or "", (d.stderr or ""):sub(1, 400)))
      end
    end
  end
  for _, scale in ipairs({ "1", "2" }) do
    local r = run({ "--conformance", "--scale", scale })
    check("gui: conformance at scale " .. scale, r.exit == 0,
      ("exit %s: %s%s"):format(exit_of(r), r.stdout or "", (r.stderr or ""):sub(1, 400)))
  end
end

local function gui_runs(vars)
  if not fs.exists(gui) then return skip("gui", "no ymir at " .. gui .. ": run `zig build gui -Dgui` first") end
  local gui_vars = { SDL_VIDEODRIVER = "dummy" }
  for name, value in pairs(vars) do gui_vars[name] = value end
  guard(project, gui_vars, project)
  local usage = proc.run(clean({ gui, "--frames", "0" }, gui_vars), { cwd = project, timeout = RUN_SECONDS })
  if usage.exit == 2 and usage.stderr:match("^usage: ymir %-p PROMPT") then
    return skip("gui", "ymir is the print-only client")
  end
  check("gui: --frames 0 exits 2", usage.exit == 2, "exit " .. exit_of(usage))
  for _, run in ipairs({
    { name = "the gallery", args = { "--gallery", "--frames", "3" } },
    { name = "the app screen on the host", args = { "--frames", "3", project } },
  }) do
    local argv = { gui }
    for _, a in ipairs(run.args) do argv[#argv + 1] = a end
    guard(project, gui_vars, project)
    local started = time.clock()
    local r = proc.run(clean(argv, gui_vars), { cwd = project, timeout = RUN_SECONDS })
    local ms = (time.clock() - started) * 1000
    check("gui: " .. run.name .. " draws 3 frames headless and exits 0", r.exit == 0,
      ("exit %s: %s"):format(exit_of(r), (r.stderr or ""):sub(1, 400)))
    check("gui: " .. run.name .. " runs under 2 s", ms < GUI_MS, ("%.0f ms"):format(ms))
  end
  gui_captures(gui_vars)
end

local function body()
  claim_root()
  home = mkdir(path.join(root, "home"))
  state = mkdir(path.join(root, "state"))
  project = mkdir(path.join(root, "proj"))
  local vars = { HOME = home, TMPDIR = mkdir(path.join(root, "tmp")), YMIR_STATE_DIR = state }
  socket_path = path.join(state, "run", "host", "server.sock")
  guard(nil, vars, project)
  local git = proc.run(clean({ "/usr/bin/git", "init", "-q", "--template=" }, vars),
    { cwd = project, timeout = 10 })
  assert(git.ok, "git init: " .. tostring(git.stderr))
  guard(project, vars, project)
  local marker = path.join(project, ".git")
  assert(physical(marker) == marker, "refuse redirected Git directory")
  local identity = line_of({ "/usr/bin/git", "rev-parse", "--show-toplevel" }, project, vars)
  assert(identity == project, "refuse project identity: " .. identity)
  print("private smoke project: " .. identity)
  for name, text in pairs(FILES) do assert(fs.write(path.join(project, name), text)) end
  local entries = assert(fs.list(project))
  local marks = {}
  for _, name in ipairs({ ".ymir", "AGENTS.md" }) do
    if fs.exists(path.join(project, name)) then marks[#marks + 1] = name end
  end
  check("project: private Git repo, no .ymir, no AGENTS.md", #marks == 0, table.concat(marks, " "))

  local plain = mkdir(path.join(root, "plain"))
  guard(nil, vars, plain)
  for name, content in pairs(FILES) do assert(fs.write(path.join(plain, name), content)) end
  local plain_clean = true
  for _, name in ipairs({ ".git", ".ymir", "AGENTS.md" }) do
    plain_clean = plain_clean and not fs.exists(path.join(plain, name))
  end
  check("project: non-Git copy, no .git, no .ymir, no AGENTS.md", plain_clean,
    "unexpected project marker")

  local version = client_run(bin, vars, { "--version" }, plain)
  check("server: version is one stdout line", version.exit == 0 and version.stderr == ""
    and version.stdout:match("^ymir%-server %S+ build %S+\n$"), version.stdout .. version.stderr)
  local help = client_run(bin, vars, { "--help" }, plain)
  check("server: help exits 0 on stdout", help.exit == 0 and help.stderr == ""
    and help.stdout:match("^usage: ymir%-server "), help.stdout .. help.stderr)
  local bad = client_run(bin, vars, {}, plain)
  check("server: no argv exits 2 on stderr", bad.exit == 2 and bad.stdout == ""
    and bad.stderr == help.stdout, bad.stdout .. bad.stderr)

  local usage = tui_run(vars, { "-p" })
  check("usage: -p without a prompt exits 2", usage.exit == 2, "exit " .. exit_of(usage))

  local fake_argv = { bin, "fake-provider", "--tool", MODEL_SCRIPT, "--tool-name", "codemode",
    "--tool-arg", "code", "--text", ANSWER }
  local fake, url = spawn_ready(clean(fake_argv, vars), vars,
    "^listening on (%S+)$", "the fake provider")
  local digits = url:match("^http://127%.0%.0%.1:(%d+)/v1$")
  local port = digits and #digits <= 5 and tonumber(digits)
  assert(port and port >= 1 and port <= 65535, "refuse invalid loopback fake provider URL")
  print("private smoke provider: " .. url .. " model=fake/m")
  vars.YMIR_PROVIDER_FAKE_URL, vars.YMIR_PROVIDER_FAKE_MODELS = url, "m"
  vars.YMIR_MODEL, vars.YMIR_TOOLS = "fake/m", "all"
  local host_argv = { bin, "--host", "--state", state, "--project", project }
  local _, socket = spawn_ready(clean(host_argv, vars), vars, "^ready unix:(%S+)$", "the host")
  assert(socket == socket_path, "refuse host socket: " .. socket)
  check("host: listens where ymir-tui looks", true)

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

  local print_vars = { SDL_VIDEODRIVER = "dummy" }
  for name, value in pairs(vars) do print_vars[name] = value end
  local function print_run(args, cwd)
    return client_run(gui, print_vars, args, cwd)
  end
  if not fs.exists(gui) then
    check("print client: installed beside ymir-server", false, "no ymir at " .. gui)
  else
    for _, case in ipairs({
      { args = { "-p" }, why = "a flag without its value" },
      { args = { "-p", "x", "--output-format", "yaml" },
        why = "--output-format is text, json or stream-json" },
    }) do
      local refused = print_run(case.args, plain)
      local prefix = "ymir -p: " .. case.why .. "\nusage: ymir -p PROMPT"
      check("print usage: " .. case.why, refused.exit == 2 and refused.stdout == ""
        and refused.stderr:sub(1, #prefix) == prefix, refused.stderr)
    end
    local print_help = print_run({ "-p", "x", "-h" }, plain)
    local tui_help = tui_run(vars, { "-p", "x", "-h" })
    check("print help: matches ymir-tui", print_help.exit == 0 and print_help.stderr == ""
      and print_help.stdout:match("^usage: ymir %-p PROMPT")
      and print_help.stdout == tui_help.stdout, print_help.stdout .. print_help.stderr)

    for _, sample in ipairs({
      { name = "non-Git ymir", binary = gui, cwd = plain },
      { name = "Git ymir", binary = gui, cwd = project },
      { name = "Git ymir-tui", binary = tui, cwd = project },
    }) do
      for _, format in ipairs({ "text", "json", "stream-json" }) do
        -- The fake tool edits an exact line. Give each run the same input bytes.
        guard(project, print_vars, sample.cwd)
        local greeting = path.join(sample.cwd, "greet.py")
        assert(fs.write(greeting, FILES["greet.py"]))
        local run = client_run(sample.binary, print_vars,
          { "-p", prompt, "--mode", "auto", "--output-format", format, sample.cwd }, sample.cwd)
        local label = sample.name .. ": " .. format
        check(label .. " exits 0", run.exit == 0, "exit " .. exit_of(run) .. " " .. run.stderr)
        local changed = fs.read(greeting) or ""
        check(label .. " edits greet.py", changed:find("GREETING = 'hello, smoke'", 1, true),
          changed)
        if format == "text" then
          check(label .. " prints the answer", run.stdout:find("SMOKE-END", 1, true), run.stdout)
        else
          local valid = true
          local last
          local count = 0
          for line in run.stdout:gmatch("[^\n]+") do
            local decoded, value = pcall(json.decode, line)
            valid = valid and decoded and type(value) == "table"
            last = value
            count = count + 1
          end
          local reply = result_of(run.stdout)
          check(label .. " ends with a completed result", valid and reply
            and last.type == "result" and reply.status == "completed" and reply.is_error == false
            and reply.result == ANSWER and (format ~= "json" or count == 1), run.stdout:sub(-400))
          if format == "stream-json" then
            check(label .. " has tool output", run.stdout:find("READ-OK", 1, true)
              and run.stdout:find("BASH-42", 1, true), tool_output(run.stdout))
          end
        end
      end
    end
  end

  -- Keep the same host and provider address, but give the TUI a direct read call.
  fake:kill()
  local read_argv = { bin, "fake-provider", "--port", digits, "--tool", "greet.py",
    "--tool-name", "read", "--tool-arg", "path", "--text", ANSWER }
  local read_url
  fake, read_url = spawn_ready(clean(read_argv, vars), vars,
    "^listening on (%S+)$", "the fake read provider")
  assert(read_url == url, "the fake read provider changed address: " .. read_url)
  tui_screen(vars)
  gui_runs(vars)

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

  if fs.exists(gui) then
    local stopped = print_run({ "-p", "say hi", "--output-format", "json", plain }, plain)
    local reply = result_of(stopped.stdout)
    check("non-Git ymir: provider gone exits 1 with an error result", stopped.exit == 1
      and reply and reply.is_error == true and type(reply.error) == "string" and reply.error ~= "",
      "exit " .. exit_of(stopped) .. " " .. stopped.stdout)
  end

  local function note_added(cwd, initial, label)
    local added = {}
    for _, name in ipairs(assert(fs.list(cwd))) do
      if not initial[name] then added[#added + 1] = name end
    end
    print("note: the runs added to the " .. label .. " project: "
      .. (#added == 0 and "nothing" or table.concat(added, " ")))
  end
  local git_entries = {}
  for _, name in ipairs(entries) do git_entries[name] = true end
  note_added(project, git_entries, "Git")
  note_added(plain, FILES, "non-Git")
end

local ok, err = pcall(body)
if not ok then check("setup", false, err) end
for _, h in ipairs(handles) do h:kill() end
if root_id then
  verify_owned()
  assert(fs.remove_tree(root))
end
summary()
os.exit(failed == 0 and 0 or 1)
