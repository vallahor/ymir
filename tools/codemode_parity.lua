-- The codemode parity run: the same codemode scripts through two ymir-server binaries, end to end, and a comparison
-- of the codemode tool result text that each one gives the model.
--
--   ymir-server script tools/codemode_parity.lua REF ZIG [--fake FILE] [--out DIR] [FILTER...]
--
-- REF is the reference ymir-server, ZIG the ymir-server under test. Run the script from the repository root. The
-- inputs are the existing cases: the codemode text golden file (its tree and its 40 scripts), the 60 scripts of the
-- evaluator golden file and the chunks of tools/codemode_bench.lua. FILTER keeps the cases whose "SET/NAME" holds it.
--
-- Each case runs once per binary in the same fresh folder under a short /tmp root: a git repository with the golden
-- tree in one commit, a private HOME, TMPDIR and state folder, and a host started with a clean environment (`env -i`),
-- so nothing of the user's ~/.ymir is read or written. The model is a fake provider on 127.0.0.1 (FILE, default
-- `fake_provider` next to REF): a rule makes its first answer one codemode call with the case's code, and its log
-- keeps each request body. The client connects to the host's socket, creates a session on the repository and starts
-- one turn. The provider text of the call is the tool message of the request after the call; is_error is the state
-- of the tool item on the wire. No real model and no network beyond 127.0.0.1.
--
-- Both texts are normalized as in server/src/runner/codemode_text_golden_test.zig: the repository folder becomes
-- ROOT, a duration " DIGITS ms" becomes " N ms" and a word that holds "/ymir-out/" becomes SPILL. Prints per case
-- `same`, `differs` with the first different byte and a window of each text, or `not run` with the reason; then the
-- counts per set. --out DIR keeps both texts of each case that is not the same. An exact approved pair
-- prints `expected` with the reason and does not fail the run. Exit 0 when every other case is the same,
-- 1 when one differs or did not run, 2 on a usage error.

-- B5 removes parallel. No other result on this script has that exemption.
local function expected_difference(id, ref, zig, vm_text, guide)
  if id == "vm/57" and ref.is_error and zig.is_error then
    -- B4 deletes the internal runner lookup, not the failed step or its later statements.
    local old = "summary: call 2 failed (line 14): bash; 1 ok; 9 not run\n" ..
      "calls[1]{n,status,tool,arg:raw}:\n  1,ok,test_run,runners\n"
    local new = "summary: call 1 failed (line 14): bash; 0 ok; 9 not run\n"
    local i, j = ref.text:find(old, 1, true)
    if i and ref.text:sub(1, i - 1) .. new .. ref.text:sub(j + 1) == zig.text then
      return "B4: only the internal runner lookup and its call number differ"
    end
  end
  if id ~= "vm/17" or ref.is_error or not zig.is_error then return nil end
  local ref_text = "function\n[]\n" .. ("parallel requires a dense callback list\n"):rep(6) ..
    "parallel callback must return a distinct live tool handle\n" ..
    "cannot read a.txt: Not_Exist\nNearest folder that exists: .. It has: data/, docs/, src/."
  if ref.text == ref_text .. guide and zig.text == vm_text .. guide then
    return "B5: parallel is absent; the name check rejects the call before any effect"
  end
end

local USAGE = "usage: ymir-server script tools/codemode_parity.lua REF ZIG [--fake FILE] [--out DIR] [FILTER...]\n"

local function absolute(p)
  if p:sub(1, 1) == "/" or p:find("^%a:") then return p end
  return path.join(fs.cwd(), p)
end

local ref, zig = arg[1], arg[2]
if not ref or not zig then
  io.stderr:write(USAGE)
  os.exit(2)
end
ref, zig = absolute(ref), absolute(zig)
local fake_bin = path.join(path.dir(ref), "fake_provider")
local out_dir
local filters = {}
local at = 3
while arg[at] do
  local a = arg[at]
  if a == "--fake" or a == "--out" then
    if not arg[at + 1] then
      io.stderr:write(USAGE)
      os.exit(2)
    end
    if a == "--fake" then fake_bin = absolute(arg[at + 1]) else out_dir = absolute(arg[at + 1]) end
    at = at + 2
  else
    filters[#filters + 1] = a
    at = at + 1
  end
end
for _, file in ipairs({ ref, zig, fake_bin }) do
  if not fs.exists(file) then
    io.stderr:write("codemode_parity: no file " .. file .. "\n")
    os.exit(2)
  end
end

local GOLDEN = "server/src/codemode/testdata/codemode_text/golden.jsonl"
local VM_GOLDEN = "server/src/codemode/testdata/vm_golden.jsonl"
local BENCH = "tools/codemode_bench.lua"
-- The prompt of each turn: the fake provider's rule answers a user message that holds it.
local PROMPT = "YMIR-PARITY-GO"
local READY_MS = 10000
local RECV_MS = 20000
-- One turn: a bench chunk in a Debug build takes some seconds.
local TURN_MS = 180000
local LINES_MAX = 200000
local CASES_MAX = 1000
local WINDOW_BEFORE, WINDOW_AFTER = 40, 120
local ENV_PATH = "PATH=/usr/bin:/bin:/usr/sbin:/sbin"

-- The cases: { set, name, code }.
local cases = {}
local tree = {}
-- The cases each filter selects: a filter that selects none stops the run.
local selected = {}
local function add(set, name, code)
  local id = set .. "/" .. name
  local keep = #filters == 0
  for i, f in ipairs(filters) do
    if id:find(f, 1, true) ~= nil then
      keep = true
      selected[i] = (selected[i] or 0) + 1
    end
  end
  if keep then
    assert(#cases < CASES_MAX, "more than " .. CASES_MAX .. " cases")
    cases[#cases + 1] = { set = set, name = name, code = code }
  end
end
local function lines_of(file)
  local text = assert(fs.read(file))
  local out = {}
  for line in text:gmatch("[^\n]+") do out[#out + 1] = line end
  return out
end
local vm_text, guide
for i, line in ipairs(lines_of(GOLDEN)) do
  local v = json.decode(line)
  if v.name == "empty" then guide = v.text:match("^%(no output%)(\n.*)$") end
  if i == 1 then tree = v.tree else add("golden", v.name, v.code) end
end
for i, line in ipairs(lines_of(VM_GOLDEN)) do
  local row = json.decode(line)
  if i == 17 then vm_text = row.text end
  add("vm", ("%02d"):format(i), row.code)
end
assert(vm_text and guide, "missing case 17 or the empty-result guide")
-- The bench chunks: `{ name = "N", code = [[...]] }`; a newline right after `[[` is not part of the string.
for name, code in assert(fs.read(BENCH)):gmatch('{ name = "([%w_]+)", code = %[%[\n?(.-)%]%] }') do
  add("bench", name, code)
end
for i, f in ipairs(filters) do
  if not selected[i] then
    io.stderr:write("codemode_parity: the filter " .. f .. " selects no case\n")
    os.exit(2)
  end
end
if #cases == 0 then
  io.stderr:write("codemode_parity: no case\n")
  os.exit(2)
end

if path.sep == "\\" then
  print("blocked: the host does not run on Windows")
  os.exit(1)
end

-- The short root: the host socket path has about 100 bytes at most. Its real path, because /tmp is a link on macOS.
local base = ("/tmp/ycp-%d"):format(math.floor(time.now() * 1000) % 1000000000)
assert(fs.mkdir(base))
local real_base = proc.run({ "/bin/pwd", "-P" }, { cwd = base }).stdout:gsub("%s+$", "")

local function replace_plain(text, from, to)
  if from == "" then return text end
  local parts, start = {}, 1
  for _ = 1, #text + 1 do
    local i, j = text:find(from, start, true)
    if not i then break end
    parts[#parts + 1] = text:sub(start, i - 1)
    parts[#parts + 1] = to
    start = j + 1
  end
  parts[#parts + 1] = text:sub(start)
  return table.concat(parts)
end

-- The run's own values out, as the golden test does: each form of the repository folder becomes ROOT, a duration
-- " N ms", a spill path (from the space before "/ymir-out/" to the next space or newline) SPILL.
local function normal(text, roots)
  for _, r in ipairs(roots) do text = replace_plain(text, r, "ROOT") end
  text = text:gsub(" %d+ ms", " N ms")
  local parts, rest = {}, text
  for _ = 1, #text do
    local k = rest:find("/ymir-out/", 1, true)
    if not k then break end
    local from = 1
    for i = k - 1, 1, -1 do
      if rest:sub(i, i) == " " then
        from = i + 1
        break
      end
    end
    local stop = rest:find("[ \n]", k) or (#rest + 1)
    parts[#parts + 1] = rest:sub(1, from - 1)
    parts[#parts + 1] = "SPILL"
    rest = rest:sub(stop)
  end
  parts[#parts + 1] = rest
  return table.concat(parts)
end

local function git(home, repo, ...)
  local date = "2000-01-01T00:00:00Z"
  local argv = { "env", "-i", ENV_PATH, "HOME=" .. home, "GIT_AUTHOR_DATE=" .. date,
    "GIT_COMMITTER_DATE=" .. date, "git", "-C", repo, "-c", "user.name=ymir", "-c",
    "user.email=ymir@example.com", "-c", "commit.gpgsign=false" }
  for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
  local r = proc.run(argv, { timeout = 60 })
  assert(r.ok, "git " .. table.concat({ ... }, " ") .. ": " .. tostring(r.error) .. " " .. tostring(r.stderr))
end

-- The text of a chat message's content: a string or a list of text parts.
local function content_text(content)
  if type(content) == "string" then return content end
  if type(content) ~= "table" then return nil end
  local parts = {}
  for _, part in ipairs(content) do
    if type(part) == "table" and type(part.text) == "string" then parts[#parts + 1] = part.text end
  end
  return table.concat(parts)
end

-- The provider text of the codemode call: the tool message of the last logged request that has one.
local function provider_text(log)
  local data = fs.read(log)
  if not data then return nil, "the fake provider logged no request" end
  local found
  for line in data:gmatch("[^\n]+") do
    if line:find('"role":"tool"', 1, true) then
      local ok, body = pcall(json.decode, line)
      if ok and type(body) == "table" and type(body.messages) == "table" then
        for _, m in ipairs(body.messages) do
          if type(m) == "table" and m.role == "tool" then found = content_text(m.content) end
        end
      end
    end
  end
  if not found then return nil, "no request holds the tool result" end
  return found
end

-- One case on one binary in `dir`: { text, is_error } or nil and why it did not run.
local function run_arm(bin, case, dir)
  local home, state, repo, tmp = path.join(dir, "h"), path.join(dir, "s"), path.join(dir, "r"), path.join(dir, "t")
  for _, d in ipairs({ home, state, repo, tmp }) do assert(fs.mkdir(d)) end
  for name, text in pairs(tree) do
    local file = path.join(repo, name)
    assert(fs.mkdir(path.dir(file)))
    assert(fs.write(file, text))
  end
  git(home, repo, "init", "-q")
  git(home, repo, "add", "-A")
  git(home, repo, "commit", "-q", "-m", "init")

  local rules = path.join(dir, "rules.tsv")
  local log = path.join(dir, "provider.log")
  assert(fs.write(rules, ("user\t%s\tcodemode\t%s\n"):format(PROMPT, json.encode({ language = "lua", code = case.code }))))
  local handles = {}
  local conn
  local function stop()
    if conn then conn:close() end
    for i = #handles, 1, -1 do handles[i]:kill() end
  end
  local ok, result, why = pcall(function()
    -- The fake provider ends when its stdin closes: a terminal keeps it open.
    local fake = assert(pty.spawn({ fake_bin, "--rules", rules, "--log", log, "--text", "done" },
      { cols = 200, rows = 5, cwd = dir }))
    handles[#handles + 1] = fake
    if not fake:wait_for("/v1", READY_MS) then return nil, "the fake provider did not start: " .. fake:screen() end
    local url = fake:screen():match("http://127%.0%.0%.1:%d+/v1")
    local host = assert(proc.spawn({ "env", "-i", ENV_PATH, "HOME=" .. home, "TMPDIR=" .. tmp .. "/",
      "YMIR_PROVIDER_FAKE_URL=" .. url, "YMIR_PROVIDER_FAKE_MODELS=m", "YMIR_MODEL=fake/m", "YMIR_TOOLS=all",
      bin, "--host", "--listen", "unix:" .. path.join(dir, "l"), "--state", state }, { cwd = home }))
    handles[#handles + 1] = host
    local ready = host:read_line(READY_MS)
    local socket = ready and ready:match("^ready unix:(%S+)$")
    if not socket then return nil, "the host did not start: " .. tostring(ready) .. " " .. host:stderr() end
    conn = assert(sock.connect(socket))
    local id = 0
    local events = {}
    local asked
    local function take(line)
      local m = json.decode(line)
      if m.method == "event" then
        events[#events + 1] = m.params
      elseif m.method and m.id ~= nil then
        asked = asked or m.method
      end
      return m
    end
    local function call(method, params)
      id = id + 1
      assert(conn:send(json.encode({ jsonrpc = "2.0", id = id, method = method, params = params })))
      for _ = 1, LINES_MAX do
        local line, err = conn:recv(RECV_MS)
        assert(line, method .. ": " .. tostring(err))
        local m = take(line)
        if m.id == id and not m.method then
          assert(m.result, method .. ": " .. json.encode(m.error or m))
          return m.result
        end
      end
      error(method .. ": no reply")
    end
    call("initialize", { protocol_version = 1, client_info = { name = "codemode_parity", version = "0" } })
    assert(conn:send(json.encode({ jsonrpc = "2.0", method = "initialized", params = {} })))
    local created = call("session/create", { root = repo })
    local session = type(created.session) == "table" and created.session.id or created.session
    call("session/subscribe", { session = session, after_seq = 0 })
    call("turn/start", { session = session, input = { text = PROMPT } })
    local done
    local deadline = time.now() + TURN_MS / 1000
    for _, e in ipairs(events) do
      if e.type == "turn.completed" then done = e end
    end
    for _ = 1, LINES_MAX do
      if done then break end
      local left = math.floor((deadline - time.now()) * 1000)
      if left <= 0 then break end
      local line = conn:recv(math.min(left, RECV_MS))
      if line then
        local m = take(line)
        if m.method == "event" and m.params.type == "turn.completed" then done = m.params end
      end
    end
    if not done then
      return nil, ("no turn.completed in %d s%s"):format(TURN_MS // 1000, asked and (" (the server asked " .. asked .. ")") or "")
    end
    local item
    for _, e in ipairs(events) do
      if e.type == "item.completed" and e.data.kind == "tool_call" and e.data.data.tool == "codemode" then item = e.data end
    end
    if not item then return nil, "no codemode tool item (turn " .. tostring(done.data.status) .. ")" end
    local text, missing = provider_text(log)
    if not text then return nil, missing end
    local is_error = item.status == "failed" or type(item.data.error) == "string"
    return { text = normal(text, { repo, (repo:gsub("^" .. real_base:gsub("%p", "%%%0"), base)) }), is_error = is_error }
  end)
  stop()
  if not ok then return nil, tostring(result) end
  return result, why
end

local function window(text, at)
  return text:sub(math.max(1, at - WINDOW_BEFORE), at + WINDOW_AFTER)
end

local function first_difference(a, b)
  local n = math.min(#a, #b)
  for i = 1, n do
    if a:byte(i) ~= b:byte(i) then return i end
  end
  if #a ~= #b then return n + 1 end
  return nil
end

local function keep(case, arm, text)
  if not out_dir then return end
  assert(fs.mkdir(out_dir))
  assert(fs.write(path.join(out_dir, ("%s_%s.%s.txt"):format(case.set, case.name, arm)), text))
end

local counts = {}
local sets = {}
local bad = 0
for index, case in ipairs(cases) do
  if not counts[case.set] then
    counts[case.set] = { same = 0, differs = 0, not_run = 0, expected = 0 }
    sets[#sets + 1] = case.set
  end
  local count = counts[case.set]
  local id = case.set .. "/" .. case.name
  local dir = path.join(real_base, tostring(index))
  local got, why = {}, {}
  for _, arm in ipairs({ { "ref", ref }, { "zig", zig } }) do
    fs.remove_tree(dir)
    got[arm[1]], why[arm[1]] = run_arm(arm[2], case, dir)
  end
  fs.remove_tree(dir)
  if not got.ref or not got.zig then
    count.not_run = count.not_run + 1
    bad = bad + 1
    print(("not run  %s: %s"):format(id, (not got.ref) and ("ref: " .. tostring(why.ref)) or ("zig: " .. tostring(why.zig))))
    if got.ref then keep(case, "ref", got.ref.text) end
    if got.zig then keep(case, "zig", got.zig.text) end
  else
    local at = first_difference(got.ref.text, got.zig.text)
    local reason = expected_difference(id, got.ref, got.zig, vm_text, guide)
    if not at and got.ref.is_error == got.zig.is_error then
      count.same = count.same + 1
      print("same     " .. id)
    elseif reason then
      count.expected = count.expected + 1
      print(("expected %s: %s"):format(id, reason))
      keep(case, "ref", got.ref.text)
      keep(case, "zig", got.zig.text)
    else
      count.differs = count.differs + 1
      bad = bad + 1
      print(("differs  %s: is_error ref %s zig %s%s"):format(id, tostring(got.ref.is_error), tostring(got.zig.is_error),
        at and (", first difference at byte " .. at) or ""))
      if at then
        print(("  ref: %q"):format(window(got.ref.text, at)))
        print(("  zig: %q"):format(window(got.zig.text, at)))
      end
      keep(case, "ref", got.ref.text)
      keep(case, "zig", got.zig.text)
    end
  end
end
fs.remove_tree(base)
for _, set in ipairs(sets) do
  local c = counts[set]
  print(("codemode_parity %s: %d same, %d expected, %d differ, %d not run"):format(set, c.same, c.expected, c.differs,
    c.not_run))
end
os.exit(bad == 0 and 0 or 1)
