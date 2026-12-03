-- The codemode parity run: the same codemode scripts through two ymir-server binaries, end to end, and a comparison
-- of the codemode tool result text that each one gives the model.
--
--   ymir-server script tools/codemode_parity.lua REF ZIG [--fake FILE] [--out DIR] [--known FILE]
--     [--record-known DECISION] [--backend fff|rg|walk|all] [--fff-lib FILE] [FILTER...]
--
-- REF is the reference ymir-server, ZIG the ymir-server under test. Run the script from the repository root. The
-- inputs are the existing cases: the codemode text golden file (its tree and its 40 scripts), the 60 scripts of the
-- evaluator golden file and the chunks of tools/codemode_bench.lua. FILTER keeps the cases whose "SET/NAME" holds it.
--
-- Each case runs once per binary in the same fresh folder under a short /tmp root: a git repository with the golden
-- tree in one commit, a private HOME, TMPDIR and state folder, and a host started with a clean environment (`env -i`),
-- so nothing of the user's ~/.ymir is read or written. The processes an arm leaves end
-- before the next arm starts. The model is a fake provider on 127.0.0.1 (FILE, default
-- `fake_provider` next to REF): a rule makes its first answer one codemode call with the case's code, and its log
-- keeps each request body. The client connects to the host's socket, creates a session on the repository and starts
-- one turn. The provider text of the call is the tool message of the request after the call; is_error is the state
-- of the tool item on the wire. No real model and no network beyond 127.0.0.1. The harness set adds helper calls
-- through the harness; a harness case with several codes runs one codemode call per turn in the same session, and
-- its text holds each call's result after a line with the call number and the call's is_error.
--
-- Both texts are normalized as in server/src/runner/codemode_text_golden_test.zig: the repository folder becomes
-- ROOT, a duration " DIGITS ms" becomes " N ms" and a word that holds "/ymir-out/" becomes SPILL. Prints per case
-- `same`, `differs` with the first different byte and a window of each text, or `not run` with the reason; then the
-- counts per set. --out DIR keeps both texts of each case that is not the same. Exit 0 when all cases are the same
-- or known, 1 when one differs or did not run, 2 on a usage error. The approved policy differences are not in this
-- suite.
--
-- Known: an approved difference has a record in the known file (--known FILE, default
-- tools/codemode_parity_known.jsonl): the case id, the decision that approves it and both texts and is_error values.
-- The case is `known` only when both arms give exactly the recorded texts; any other output differs, also when the
-- two arms now agree (then remove the record). A known case never counts as same. --record-known DECISION writes a
-- record with that decision for each selected case that is not the same; select only the approved cases.
--
-- Search arms: a case whose code calls grep, find, scout, where or refs runs once per search backend the release
-- ships (--backend, default all: fff, rg and the walk); every other case runs once. On an arm both binaries get the
-- same environment: YMIR_FFF_LIB=FILE (fff arm, --fff-lib), /opt/homebrew/bin first on PATH (rg arm), and the arm
-- forced by each binary's own YMIR_SEARCH value. The case id gets the arm (`results/scout_ops@rg`) and the counts go
-- to the set `SET@ARM`. Each binary reports the backend that answered a search call in the wire item's result
-- (`{"search":"rg"}`, with "wanted" on a fallback). The case is void, a failure, when a call fell back from the
-- arm on a binary; it differs when the two binaries do not both answer on the arm, both route the calls to other
-- backends (a capability route, no "wanted") or both name no backend.

local USAGE = "usage: ymir-server script tools/codemode_parity.lua REF ZIG [--fake FILE] [--out DIR] [--known FILE]" ..
  " [--record-known DECISION] [--backend fff|rg|walk|all] [--fff-lib FILE] [FILTER...]\n"

local function absolute(p)
  if p:sub(1, 1) == "/" then return p end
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
local known_file = absolute("tools/codemode_parity_known.jsonl")
local record_decision
local backend = "all"
-- --set SET: only the cases of one set (the driver gives it to the run of each set).
local only_set
-- --part N: only the Nth slice of PART_CASES cases of that set (the driver splits a large set).
local only_part
local PART_CASES = 400
local fff_lib = os.getenv("YMIR_FFF_LIB")
if fff_lib == "" then fff_lib = nil end
if fff_lib then fff_lib = absolute(fff_lib) end
local filters = {}
local at = 3
while arg[at] do
  local a = arg[at]
  if a == "--fake" or a == "--out" or a == "--known" or a == "--record-known" or a == "--backend" or
    a == "--fff-lib" or a == "--set" or a == "--part" then
    if not arg[at + 1] then
      io.stderr:write(USAGE)
      os.exit(2)
    end
    if a == "--fake" then fake_bin = absolute(arg[at + 1])
    elseif a == "--out" then out_dir = absolute(arg[at + 1])
    elseif a == "--known" then known_file = absolute(arg[at + 1])
    elseif a == "--backend" then backend = arg[at + 1]
    elseif a == "--fff-lib" then fff_lib = absolute(arg[at + 1])
    elseif a == "--set" then only_set = arg[at + 1]
    elseif a == "--part" then only_part = assert(math.tointeger(tonumber(arg[at + 1])), USAGE)
    else record_decision = arg[at + 1] end
    at = at + 2
  else
    filters[#filters + 1] = a
    at = at + 1
  end
end
-- The search arms: the YMIR_SEARCH value of each binary and the "search" value that shows the arm answered.
local ARM_NAMES = { "fff", "rg", "walk" }
local ARMS = {
  fff = { ref = "fff", zig = "fff", answered = "fff" },
  rg = { ref = "rg", zig = "rg", answered = "rg" },
  walk = { ref = "odin", zig = "builtin", answered = "odin" },
}
local RG_DIR = "/opt/homebrew/bin"
local arms = {}
if backend == "all" then
  arms = ARM_NAMES
elseif ARMS[backend] then
  arms = { backend }
else
  io.stderr:write(USAGE)
  os.exit(2)
end
local needs = { ref, zig, fake_bin }
for _, a in ipairs(arms) do
  if a == "fff" then
    if not fff_lib then
      io.stderr:write("codemode_parity: the fff arm needs --fff-lib FILE\n")
      os.exit(2)
    end
    needs[#needs + 1] = fff_lib
  elseif a == "rg" then
    needs[#needs + 1] = path.join(RG_DIR, "rg")
  end
end
for _, file in ipairs(needs) do
  if not fs.exists(file) then
    io.stderr:write("codemode_parity: no file " .. file .. "\n")
    os.exit(2)
  end
end

local GOLDEN = "server/src/codemode/testdata/codemode_text/golden.jsonl"
local VM_GOLDEN = "server/src/codemode/testdata/vm_golden.jsonl"
local BENCH = "tools/codemode_bench_chunks.lua"
-- The prompt of each turn: the fake provider's rule answers a user message that holds it.
local PROMPT = "YMIR-PARITY-GO"
local READY_MS = 10000
local RECV_MS = 20000
-- One turn: a bench chunk in a Debug build takes some seconds.
local TURN_MS = 180000
local LINES_MAX = 200000
local CASES_MAX = 2000
local WINDOW_BEFORE, WINDOW_AFTER = 40, 120
local ENV_PATH = "PATH=/usr/bin:/bin:/usr/sbin:/sbin"

-- Definitions whose signatures span lines or start with an attribute, in three grammars.
local SIGNATURE_TREE = {
  ["s/a.odin"] = "package p\n\nThing :: struct {\n\tx: int,\n}\n\n@(private)\n" ..
    "started :: proc(s: int, name: string) -> int {\n\treturn s\n}\n\n" ..
    "ensure :: proc(\n\ts: int,\n\tlast := false,\n) -> int {\n\treturn s\n}\n",
  ["s/b.zig"] = "pub fn add(\n    a: u32,\n    b: u32,\n) u32 {\n    return a + b;\n}\n",
  ["s/c.py"] = "@decorator\ndef top(a,\n        b):\n    return a\n",
}

-- Definitions with headers over several lines, children and calls: region, skeleton and callees.
local SHAPE_TREE = {
  ["s/a.odin"] = "package p\n\n@(private)\nstarted :: proc(s: int, name: string) -> int {\n" ..
    "\treturn s\n}\n\nensure :: proc(\n\ts: int,\n\tlast := false,\n) -> int {\n" ..
    "\treturn started(s, \"x\")\n}\n\nrun :: proc() {\n\tensure(1)\n\tstarted(2, \"y\")\n}\n",
  ["s/b.zig"] = "pub const S = struct {\n    pub fn add(\n        a: u32,\n        b: u32,\n" ..
    "    ) u32 {\n        return a + b;\n    }\n\n    pub fn run() u32 {\n" ..
    "        return add(1, 2);\n    }\n};\n",
  ["s/c.py"] = "class Box:\n    @decorator\n    def get(self,\n            key):\n" ..
    "        return key\n\n    def put(self):\n        return self.get(1)\n\n\n" ..
    "def top(a,\n        b):\n    return put(a)\n",
}

-- The cases: { set, name, code }.
local cases = {}
local tree = {}
-- The cases each filter selects: a filter that selects none stops the run.
local selected = {}
-- The sets in the order of their first case, and the filters that select a case of each set.
local set_order, set_filters = {}, {}
-- opts: kind ("description" or "cost"), rules (more fake provider rule lines), want (texts each arm's text must hold), child ({ marker, evidence }: a logged
-- request whose first user message holds marker must hold evidence) and wire ({ [n] = method }: a wire call with
-- the session after call n). The optional tree replaces the default source files.
-- The calls that reach a search backend: the grep, find and scout tools and the where and refs helpers.
local SEARCH_CALLS = { "tools%.grep%s*[{(]", "tools%.find%s*[{(]", "tools%.scout%s*[{(]",
  "%f[%w_]where%s*[{(]", "%f[%w_]refs%s*[{(]", "pcall%(%s*where%s*,", "pcall%(%s*refs%s*," }
local function searches(code)
  local all = type(code) == "table" and table.concat(code, "\n") or code
  for _, pattern in ipairs(SEARCH_CALLS) do
    if all:find(pattern) then return true end
  end
  return false
end
local function add(set, name, code, opts)
  if only_set and set ~= only_set then return end
  local case_arms = searches(code) and arms or { false }
  for _, arm in ipairs(case_arms) do
    local id = set .. "/" .. name .. (arm and ("@" .. arm) or "")
    local keep = #filters == 0
    for i, f in ipairs(filters) do
      if id:find(f, 1, true) ~= nil then
        keep = true
        selected[i] = (selected[i] or 0) + 1
        set_filters[set] = set_filters[set] or {}
        set_filters[set][i] = true
      end
    end
    if keep and not set_filters[set .. "\0seen"] then
      set_filters[set .. "\0seen"] = true
      set_order[#set_order + 1] = set
    end
    if keep then
      assert(#cases < CASES_MAX, "more than " .. CASES_MAX .. " cases")
      opts = opts or {}
      cases[#cases + 1] = { set = set, name = name, code = code, kind = opts.kind, want = opts.want,
        child = opts.child, wire = opts.wire, rules = opts.rules, restart = opts.restart, checks = opts.checks,
        tree = opts.tree, prompt = opts.prompt, arm = arm or nil }
    end
  end
end
local function lines_of(file)
  local text = assert(fs.read(file))
  local out = {}
  for line in text:gmatch("[^\n]+") do out[#out + 1] = line end
  return out
end
for i, line in ipairs(lines_of(GOLDEN)) do
  local v = json.decode(line)
  if i == 1 then
    tree = v.tree
  elseif v.name == "find_limit" then
    -- In the live comparison the host makes private files at the repo root.
    -- Use the two files in src to test truncation without those files.
    add("golden", v.name, 'text(tools.find{pattern="*", path="src", limit=1})',
      { want = { "shown: 1 of 2 files" } })
  else
    add("golden", v.name, v.code)
  end
end
for i, line in ipairs(lines_of(VM_GOLDEN)) do
  local row = json.decode(line)
  add("vm", ("%02d"):format(i), row.code)
end
-- The bench chunks: `{ name = "N", code = [[...]] }`; a newline right after `[[` is not part of the string.
for name, code in assert(fs.read(BENCH)):gmatch('{ name = "([%w_]+)", code = %[%[\n?(.-)%]%] }') do
  add("bench", name, code)
end
add("harness", "read", 'text(tools.read{path="src/a.go"})')
add("harness", "read_unknown_field", 'text(tools.read{path="src/a.go", bogus=1})')
-- Replay the first Zig script from tslog rep 1 on the same files in both arms.
local tslog_tree = {}
for _, name in ipairs({ "README.md", "tsconfig.json", "src/a.ts", "src/b.ts", "src/c.ts", "src/d.ts", "src/logger.ts" }) do
  tslog_tree[name] = assert(fs.read(path.join("tools/parity_tslog", name)))
end
add("harness", "tslog_read_git", [[for _,p in ipairs({"src/a.ts","src/b.ts","src/c.ts","src/d.ts","src/logger.ts"}) do text(tools.read{path=p}) end; text(tools.ls{path="."}); text(git{})]],
  { tree = tslog_tree })
add("harness", "query_runs", 'local r = query{from="runs"}\ntext(r.text)\ntext(tostring(r.count))')
add("harness", "query_where", 'local r = query{from="runs", where={state="running"}, select={"id","state"}, limit=5}\n' ..
  'text(r.text)\ntext(tostring(r.count))')
add("harness", "store_load", { 'store("parity", {n = 7, s = "seven"})\ntext("stored")',
  'local v = load("parity")\ntext(type(v))\ntext(tostring(v and v.n) .. " " .. tostring(v and v.s))' })
-- The text of this case is the codemode tool's description in the first request of a main session, not a result.
add("harness", "description_main", 'text("x")', { kind = "description" })
-- Scenarios: several calls of one session, with the state each arm must show next to the text comparison.
add("harness", "scout_clone", {
  'local r = tools.scout{path = "src", queries = {{id = "h", op = "occurrences", pattern = "parse_args"}}}\n' ..
    'text(r)\nstore("sid", tostring(r):match("s%d+%-%w+"))',
  'local r = start{task = "parity clone child", name = "parity clone child", scout = {{clone = load("sid")}}}\n' ..
    'text(r.text)' },
  { child = { "parity clone child", "parse_args reads the flags" } })
-- Keep the child's tree even if it ends before the count. A clean tree at the base can
-- disappear as soon as the host's cleanup runs.
add("harness", "start_worktree", {
  'local r = start{task = "PARITY-WORKTREE: leave a file in your checkout", name = "parity worktree child", ' ..
    'scout_skip = "parity check"}\ntext(r.text)',
  'text(tools.bash{command = "git worktree list --porcelain | grep -c ^worktree"})' }, {
  want = { "\n2" }, rules = { "user\tPARITY-WORKTREE\tcodemode\t" .. json.encode({
    language = "lua", code = 'tools.write{path = "kept.txt", content = "keep this worktree\\n"}',
  }) },
})
add("harness", "plan_fan_out", {
  'local r = plan{title = "parity fan", steps = {{title = "a", task = "task a", scout_skip = "parity"},\n' ..
    '  {title = "b", task = "task b", scout_skip = "parity"},\n' ..
    '  {title = "c", task = "task c", needs = {1}, scout_skip = "parity"},\n  {title = "d", task = "task d"}}}\n' ..
    'text(r.text)',
  'text(query{from = "steps", select = {"n", "title", "state"}}.text)' })
add("harness", "outcome_barrier", {
  'tools.bash({command = "exit 3"}, {structured = true})\ntools.bash{command = "echo after > after.txt"}\n' ..
    'tools.bash{command = "echo c >> cleanup.txt", always = true}',
  'text(tools.bash{command = "ls after.txt cleanup.txt 2>&1; wc -l < cleanup.txt"})' },
  { want = { "No such file", "cleanup.txt" } })
add("harness", "tests_log", 'local r = tests{}\ntext(r.text)\nif r.log then text(tools.bash{command = "test -f \'" ..\n' ..
  '  r.log .. "\' && echo log-exists"}) end', {
  want = { "ok 0 tests", "log-exists" },
  checks = { runners = {
    { id = "tests", run = { "/usr/bin/printf", "parity test passed\n" }, format = "lines" },
  } },
})
-- A runner that prints no test result: the failure quotes the first line of its log.
add("harness", "tests_no_result", 'local r = tests{}\ntext(r.text)', {
  checks = { runners = {
    { id = "tests", run = { "/bin/sh", "-c", "echo runner-complaint >&2; exit 2" }, format = "lines" },
  } },
})
-- Both streams: the log holds them in written order, so the first line is stderr's.
add("harness", "tests_no_result_both", 'local r = tests{}\ntext(r.text)', {
  checks = { runners = {
    { id = "tests", run = { "/bin/sh", "-c", "echo err >&2; echo out; exit 2" }, format = "lines" },
  } },
})
-- An unread failed tests{}: the next call with an effect stops the run; the summary names the
-- runner's nested calls.
add("harness", "tests_fail_unread", 'tools.bash{command = "true"}\ntests{}\ntools.bash{command = "echo after"}', {
  checks = { runners = {
    { id = "tests", run = { "/bin/sh", "-c", "echo 'FAIL t1'; exit 1" }, format = "lines" },
  } },
})
-- An unread failed steps{} runner step: the summary names test_run runners, test_run command, bash and test_run parse.
add("harness", "steps_runners", 'tools.bash{command = "true"}\nsteps{"/usr/bin/false"}\n' ..
  'tools.bash{command = "echo after"}', {
  checks = { runners = { { id = "tests", run = { "/usr/bin/false" }, format = "lines" } } },
})
-- An unread failed gate{}: the job script's start line names the test_run log, and test_run parse reads it.
add("harness", "gate_marker", 'tools.bash{command = "true"}\ngate{}\ntools.bash{command = "echo after"}', {
  checks = { runners = { { id = "tests", run = { "/usr/bin/false" }, format = "lines" } }, gate = { "true", "tests" } },
})
add("harness", "headless_fail_unread", 'tools.bash{command = "true"}\nheadless{}\n' ..
  'tools.bash{command = "echo after"}', {
  checks = { runners = {
    { id = "headless", run = { "/bin/sh", "-c", "echo 'FAIL t1'; exit 1" }, format = "lines" },
  } },
})
local RESTART_TASK = "RESTART-WORKER: one effect"
-- The restart scenario: the host dies after the worker's tool result and before main takes the completion notice,
-- then starts again on the same state. Recovery keeps the run and its result, gives one notice and does not repeat
-- the effect: tool_effects 1 and parent_notices 1 on each binary.
add("cost", "supervisor_restart", {
  ('local r = start{task = %q, name = "restart worker", scout_skip = "parity"}\n'):format(RESTART_TASK) ..
    'text(r.text)',
  'local r = query{from = "runs", where = {name = "restart worker"}, select = {"id", "state"}}\n' ..
    'assert(r.count == 1, r.text)\nwait_workers{ids = {r.rows[1].id}, seconds = 30}\n' ..
    'text(query{from = "runs", select = {"id", "state"}}.text)' },
  { kind = "cost", restart = true, wire = { [1] = "restart" }, rules = { "user\tRESTART-WORKER\tcodemode\t" ..
    json.encode({ language = "lua", code = 'text(tools.bash{command = "echo x >> \\"$TMPDIR/effect.txt\\""})' }) } })
-- The cost scenario: main discovers once, starts a worker with the scout evidence, the worker runs a focused test and
-- keeps its log, main queries in one call, the context folds, main resumes. It records cost proxies, not equality.
add("cost", "worker_flow", {
  'local r = tools.scout{path = "src", queries = {{id = "h", op = "occurrences", pattern = "parse_args"}}}\n' ..
    'text(r)\nstore("sid", tostring(r):match("s%d+%-%w+"))',
  'local r = start{task = "COST-WORKER: run the focused test", name = "cost worker", scout = {{clone = load("sid")}}}\n' ..
    'store("w", r.run)\ntext(r.text)',
  'pcall(wait, {ids = {load("w")}, seconds = 60})\ntext(query{from = "runs", select = {"id", "state"}}.text)\n' ..
    'text(query{from = "mail", select = {"sender", "text"}}.text)',
  'text(tostring(load("sid")))' },
  { kind = "cost", wire = { [3] = "context/compact" }, rules = { "user\tCOST-WORKER\tcodemode\t" .. json.encode({
    language = "lua", code = 'local ok, r = pcall(tests, {names = {"parse_args"}})\ntext(r)' }) } })
add("harness", "fold_load", { 'store("fold", {n = 3})\ntext("stored")',
  'local v = load("fold")\ntext(tostring(v and v.n))' }, { wire = { [1] = "context/compact" }, want = { "\n3" } })
-- The results set: failure reports, hints, traces, notes after a run and the store, load and discovery texts.
local function lines_code(n, fmt_line)
  local out = {}
  for i = 1, n do out[i] = fmt_line:format(i) end
  return table.concat(out, "\n")
end
-- Serialize before inspecting fields. Preserve the keys; only duration is run-specific.
local function bash_data(command, limit)
  return ('local r = tools.bash({command=%q, timeout=%d, expect="any"}, {structured=true})\n')
    :format(command, limit) .. 'assert(type(r.ms)=="number" and r.ms == r.metadata.ms); ' ..
    'r.ms=0; r.metadata.ms=0; ' ..
    'if r.timed_out then assert(r.text:find("timed out after 1 s",1,true)); ' ..
    'local s=r.text:gsub("(exit 137 · )[%d.]+ s", "%1<duration>"); ' ..
    's=s:gsub("(stack of sleep %(pid )%d+", "%1<pid>"); ' ..
    's=s:gsub("Thread_%d+", "Thread_<id>"); ' ..
    'r.text=s:gsub("\\n  [^\\n]+  %(in [^\\n]+%)", "\\n  <frame>") end; ' ..
    'text(json.encode(r))'
end
local RESULTS = {
  { "io_reuse_bytes", 'local rows={}; for i=1,40 do local f=assert(io.tmpfile()); ' ..
    'assert(f:seek("set",7340031)); assert(f:write(string.char(i))); ' ..
    'assert(f:seek("set",0)); assert(f:read(1):byte()==0); assert(f:seek("end",-1)); ' ..
    'rows[i]=assert(f:read(1)):byte(); assert(f:close()) end; text(table.concat(rows,","))',
    { want = { "1,2,3,4,5,6,7,8,9,10,", ",36,37,38,39,40" } } },
  { "git_data_no_upstream", 'local r=git_data{}; ' ..
    'text(r.branch.." "..tostring(r.ahead).." "..tostring(r.behind))',
    { want = { "main -1 -1" } } },
  { "bash_data_job", 'local opt={structured=true}; ' ..
    'local b=tools.bash({command="printf yes",background=true},opt); ' ..
    'assert(b.job==b.metadata.job and b.exit==-1 and b.state=="running"); ' ..
    'local j=tools.bash({job=b.job,wait=10,status_only=true},opt); ' ..
    'local d=json.decode(json.encode(j)); assert(d.job==b.job and d.state==d.metadata.state); ' ..
    'assert(d.exit==0 and d.tail==nil and d.metadata.tail==nil); ' ..
    'text(json.encode(b)); text(json.encode(j))',
    { want = { '"state":"running"', '"exit":0' } } },
  { "bash_data_ok", bash_data("printf yes", 10), { want = { '"ok":true', '"exit":0' } } },
  { "bash_data_bad", bash_data("exit 7", 10), { want = { '"ok":false', '"exit":7' } } },
  { "bash_data_timeout", bash_data("sleep 3", 1), { want = { '"timed_out":true' } } },
  { "io_reuse_300", 'local first; for i=1,300 do local f=assert(io.tmpfile()); ' ..
    'assert(f:write(tostring(i))); assert(f:seek("set",0)); ' ..
    'assert(f:read("*a")==tostring(i)); assert(f:close()); first=first or f end; ' ..
    'assert(io.type(first)=="closed file"); text("300 files read and closed")',
    { want = { "300 files read and closed" } } },
  { "io_open_read", 'local f = assert(io.open("f", "rb")); text(f:read("*a")); f:close()',
    { tree = { f = "read fixture" }, want = { "read fixture" } } },
  { "io_write_close", 'local f = assert(io.open("f", "w")); f:write("changed"); ' ..
    'assert(f:close()); local r = assert(io.open("f")); text(r:read("*a")); r:close()',
    { tree = { f = "before" }, want = { "changed" } } },
  { "io_lines", 'for line in io.lines("f") do text("line:"..line) end',
    { tree = { f = "one\ntwo" }, want = { "line:one\nline:two" } } },
  { "os_execute", 'local ok, how, code = os.execute("exit 0"); ' ..
    'text(tostring(ok)..":"..how..":"..code)', { want = { "true:exit:0" } } },
  { "os_remove", 'text("removed:"..tostring(os.remove("f")))',
    { tree = { f = "remove me" }, want = { "removed:true" } } },
  { "os_getenv_credential", 'local ok, why = pcall(os.getenv, "TEST_".."TOKEN"); ' ..
    'text(tostring(ok)..":"..tostring(why))', { want = { "refused" } } },
  { "io_read_three_pieces", 'local f = assert(io.open("pages.bin", "rb"))\n' ..
    'for i = 1, 3 do local s = assert(f:read(1048512)); local b = s:sub(1,1)\n' ..
    'assert(s == b:rep(#s)); text("piece "..i..":"..#s..":"..b:byte()) end\n' ..
    'assert(f:read(1) == nil); f:close()',
    { tree = { ["pages.bin"] = string.rep("a", 1048512) .. string.rep("b", 1048512) .. "\0" },
      want = { "piece 1:1048512:97", "piece 2:1048512:98", "piece 3:1:0" } } },
  { "script_error_summary", 'tools.write{path="w1.txt", content="a\\n"}\nlocal x = nil\nlocal y = x.field\n' ..
    'tools.write{path="w2.txt", content="b\\n"}' },
  { "tool_error_summary", 'tools.write{path="w1.txt", content="a\\n"}\ntext(tools.read{path="src/a.go"})\n' ..
    'tools.edit{path="src/b.go", oldText="no such text", newText="x"}\ntools.write{path="w2.txt", content="b\\n"}\n' ..
    'tools.write{path="w3.txt", content="c\\n"}' },
  { "summary_many_calls", lines_code(20, 'tools.write{path="m/f%02d.txt", content="x\\n"}') ..
    '\ntools.edit{path="src/b.go", oldText="no such text", newText="x"}\n' ..
    lines_code(12, 'tools.write{path="n/g%02d.txt", content="y\\n"}') },
  { "trace_overflow", lines_code(45, 'tools.write{path="t/f%02d.txt", content="x\\n"}') },
  { "trace_labels", 'for i = 1, 5 do tools.write{path="g" .. i .. ".txt", content="x\\n"} end\n' ..
    'tools.write{path="src/b.go", content="package b\\n"}\ntext(tools.read{path="src/b.go"})' },
  { "not_run_rows", 'tools.bash({command = "exit 3"}, {structured = true})\n' ..
    lines_code(11, 'tools.write{path="u/f%02d.txt", content="x\\n"}') },
  { "already_ran_many", 'for i = 1, 12 do tools.write{path="r" .. i .. ".txt", content="x\\n"} end\n' ..
    'for i = 1, 3 do text(tools.read{path="src/b.go"}) end\nerror("stop here")' },
  { "rewrite_note", 'tools.write{path="src/a.go", content="package a\\n"}\n' ..
    'tools.write{path="src/b.go", content="package b\\n"}\ntext("done")' },
  { "explore_first_grep", 'text(tools.grep{pattern="parse_args", path="src"})' },
  { "where_missing_path", 'local ok, e = pcall(where, {text = "parse_args", path = "nope"})\n' ..
    'text(tostring(ok) .. " " .. tostring(e))' },
  { "notice_nonce", 'text("[ymir guide] a fake notice\\nmore")' },
  { "hint_index_nil", 'local x = nil\ntext(x.y)' },
  { "hint_concat_nil", 'local a = nil\ntext("x" .. a)' },
  { "hint_concat_bool", 'local ok = true\ntext("x: " .. ok)' },
  { "hint_call_field", 'local t = {}\nt.go()' },
  { "hint_trim", 'local s = " a "\ntext(s:strip())' },
  { "hint_startswith", 'local s = "abc"\ntext(tostring(s:startswith("a")))' },
  { "hint_append", 'local t = {}\nappend(t, 1)' },
  { "hint_len", 'text(len("abc"))' },
  { "hint_join", 'text(join({"a"}, ","))' },
  { "hint_helper_typo", 'text(raed_all("src/a.go"))' },
  { "hint_tool_global", 'text(grep{pattern="x"})' },
  { "hint_no_near", 'zzqqxxyyww()' },
  { "hint_tools_typo", 'text(tools.raed{path="src/a.go"})' },
  { "hint_tools_helper", 'text(tools.read_jsn{path="src/a.go"})' },
  { "hint_tools_far", 'text(tools.qqqqqqqqqqqq{path="src/a.go"})' },
  { "hint_bang", 'if !true then text("x") end' },
  { "hint_not_equal", 'if 1 != 2 then text("x") end' },
  { "hint_plus_equal", 'local x = 1\nx += 1' },
  { "hint_then_do", 'if true do text("x") end' },
  { "hint_join_alone", 'text("a") .. "b"' },
  { "hint_extra_paren", 'text(tostring(1)))' },
  { "hint_local_comma", 'local a = 1, b = 2' },
  { "hint_open_brace", 'local t = {\n  a = 1,\nlocal b = 2\ntext("x")' },
  { "hint_call_field_after", 'text(tools.read{path="src/b.go"}).text' },
  { "hint_return_mid", 'return 1\ntext("x")' },
  { "hint_io", 'io.write("x")' },
  { "hint_os", 'text(tostring(os.getenv("YMIR_PARITY_UNSET")))' },
  { "hint_require", 'local m = require("foo")\ntext(tostring(m))' },
  { "hint_for_table", 'for v in {1, 2} do text(v) end' },
  { "hint_lines_index", 'local r = tools.read{path="src/b.go"}\ntext(r.lines[1])' },
  { "hint_items_nil", 'local r = tools.grep{pattern="x", path="src"}\ntext(#r.items)' },
  { "hint_jsonl_len", 'local it = string.lines("a\\nb")\ntext(#it)' },
  { "hint_json_mixed", 'store("k", {1, 2, a = 3})' },
  { "hint_json_sparse", 'local t = {}\nt[1] = 1\nt[3] = 3\nstore("k", t)' },
  { "hint_bash_exit", 'tools.bash{command = "exit 3"}\ntools.write{path="w.txt", content="x"}' },
  { "hint_check_text", 'local r = check{paths = {"src/a.go"}}\ntext(r.text)' },
  { "hint_long_string", 'text([[a]]b]])' },
  { "hint_quote_escape", 'tools.write{path="w.txt", content="a \\"b\\" \\n' .. "\n" .. 'c"}' },
  { "hint_lines_two", 'for i, l in string.lines("a\\nb") do text(l) end' },
  { "hint_string_lines_method", 'local s = tools.read{path="src/b.go"}\nfor l in s.lines do text(l) end' },
  { "hint_git_field", 'text(git{stat = true})' },
  { "error_table", 'error({code = 1})' },
  { "error_empty", 'error("")' },
  { "excerpt_long_line", 'local s = "' .. string.rep("a", 200) .. '" .. nil' },
  { "store_value_limit", 'store("big", string.rep("a", 1048600))' },
  { "store_budget", 'for i = 1, 5 do store("b" .. i, string.rep("x", 1000000)) end' },
  { "store_function", 'store("f", function() end)' },
  { "store_number_key", 'store(1, 2)\ntext(tostring(load(1)))' },
  { "store_long_key", 'local a = string.rep("k", 1500) .. "a"\nlocal b = string.rep("k", 1500) .. "b"\n' ..
    'store(a, 1)\nstore(b, 2)\ntext(tostring(load(a)) .. " " .. tostring(load(b)))\n' ..
    'text(tostring(load(string.rep("k", 900))))' },
  { "store_nil", 'store("n", nil)\ntext(tostring(load("n")))' },
  { "load_missing_key", 'local v, e = load("nokey")\ntext(tostring(v))\ntext(tostring(e))' },
  { "load_missing_or", 'text(tostring(load("nokey") or "default"))' },
  { "load_chunk", 'local f = load("return 1 + 1")\ntext(tostring(f()))' },
  { "load_bad_chunk_two_args", 'local v, e = load("nokey", nil)\ntext(tostring(v))\ntext(tostring(e))' },
  { "load_bad_syntax", 'local v, e = load("x =")\ntext(tostring(v))\ntext(tostring(e))' },
  { "load_key_wins", 'store("return 5", 7)\ntext(tostring(load("return 5")))' },
  { "load_table_arg", 'text(tostring(load({})))' },
  { "load_number_arg", 'local ok, e = pcall(load, 42)\ntext(tostring(ok))\ntext(tostring(e))' },
  { "loadfile_absent", 'local ok, e = pcall(loadfile, "x.lua")\ntext(tostring(ok))\ntext(tostring(e))' },
  { "dofile_absent", 'dofile("x.lua")' },
  { "require_file", 'tools.write{path="pmod.lua", content="#!/bin/lua\\nreturn {v = 7, name = ...}\\n"}\n' ..
    'local m = require("pmod")\ntext(m.v .. " " .. m.name .. " " .. tostring(require("pmod") == m))' },
  { "discover_signature_miss", 'text(signature("nope_tool"))' },
  { "discover_contract_miss", 'text(contract("nope_tool"))' },
  { "discover_tool_miss", 'text(tools.nope_tool{})' },
  { "discover_prefix_tool", 'text(tools.mcp__ymir__read{path="src/b.go"})' },
  { "discover_prefix_miss", 'text(tools.mcp__ymir__nope{})' },
  { "discover_helper_alias", 'text(tools.git{})' },
  { "scout_orient", 'text(tools.scout{path="src", queries={{id="o", op="orient"}}})' },
  { "scout_ops", 'text(tools.scout{path="src", queries={{id="f", op="files"}, {id="s", op="symbols"},\n' ..
    '  {id="h", op="occurrences", pattern="parse_args"}, {id="b", op="body", from="h"},\n' ..
    '  {id="d", op="definition", symbol="parse_args"}, {id="r", op="references", symbol="parse_args"}}, view="full"})' },
  { "scout_compact", 'text(tools.scout{path="src", queries={{id="h", op="occurrences", pattern="func"}}})' },
  { "scout_watch", 'text(tools.scout{path="src", watch=true, queries={{id="o", op="orient"}}})' },
  { "scout_watch_off", 'text(tools.scout{watch=false})' },
  { "scout_bad_control", 'text(tools.scout{path="src", bogus=1, queries={{id="o", op="orient"}}})' },
  { "scout_nine", 'local q = {}\nfor i = 1, 9 do q[i] = {id = "q" .. i, op = "orient"} end\n' ..
    'text(tools.scout{path="src", queries=q})' },
  { "scout_bad_recall", 'text(tools.scout{recall="s9-zz"})' },
  -- The signature of a match's definition: an attribute line, a header over several lines,
  -- a struct.
  { "grep_definition_signature",
    'text(tools.grep{pattern="return|x: int", path="s", expand="definition"})',
    { tree = SIGNATURE_TREE } },
  -- The signature of the definition that holds a line, over several lines.
  { "region_signature",
    'text(tools.read{path="s/a.odin", region=10})\ntext(tools.read{path="s/b.zig", region=3})\n' ..
    'text(tools.read{path="s/c.py", region=4})\ntext(tools.read{path="s/c.py", region=12})',
    { tree = SHAPE_TREE } },
  -- A skeleton shows each child by its whole declaration.
  { "skeleton_signature",
    'text(tools.read{path="s/b.zig", symbol="S", skeleton=true})\n' ..
    'text(tools.read{path="s/c.py", symbol="Box", skeleton=true})\n' ..
    'text(tools.read{path="s/a.odin", symbol="ensure", skeleton=true})',
    { tree = SHAPE_TREE } },
  -- A callee line shows the whole declaration of the definition called.
  { "callees_signature",
    'text(tools.read{path="s/a.odin", symbol="run", callees=true})\n' ..
    'text(tools.read{path="s/b.zig", symbol="run", callees=true})\n' ..
    'text(tools.read{path="s/c.py", symbol="top", callees=true})',
    { tree = SHAPE_TREE } },

  { "scout_bad_op", 'text(tools.scout{path="src", queries={{id="x", op="nope"}}})' },
  { "scout_recall", { 'local r = tools.scout{path="src", queries={{id="h", op="occurrences", pattern="parse_args"}}}\n' ..
    'store("sid", tostring(r):match("s%d+%-%w+"))\ntext(r)', 'text(tools.scout{recall=load("sid")})' } },
}
for _, c in ipairs(RESULTS) do add("results", c[1], c[2], c[3]) end
add("results", "store_reopen", { 'store("durable", {n = 9})\ntext("stored")',
  'local v = load("durable")\ntext(tostring(v and v.n))' }, { wire = { [1] = "reopen" } })
-- The store budget is per run: two runs of 3 MB each pass; one key stored 5 times in one run counts 5 times.
add("results", "store_budget_runs", { 'for i = 1, 3 do store("a" .. i, string.rep("x", 1000000)) end\ntext("one")',
  'for i = 1, 3 do store("b" .. i, string.rep("x", 1000000)) end\ntext("two")' })
add("results", "store_budget_replace", { 'for i = 1, 5 do store("a1", string.rep("x", 1000000)) end' })
-- The registry set: the generated cases (tools/codemode_cases.lua writes the file from the reference's registry).
local CASES_FILE = "tools/codemode_cases.jsonl"
if fs.exists(CASES_FILE) then
  for _, line in ipairs(lines_of(CASES_FILE)) do
    local v = json.decode(line)
    if v.id then add("registry", v.id, v.code, { tree = v.tree, prompt = v.prompt }) end
  end
end
-- The host tool test_run: its actions and refusals, called directly by a script.
local TEST_RUN_CHECKS = { runners = {
  { id = "tests", run = { "/bin/sh", "-c", "echo 'FAIL t1'; exit 1", "{args}" }, format = "lines",
    dirs = { "src" } },
  { id = "headless", run = { "/usr/bin/printf", "ok\n" }, timeout = 30 },
}, gate = { "tests", "headless" } }
local TEST_RUN_CASES = {
  { "runners_none", 'text(tools.test_run{action = "runners"})' },
  { "runners", 'text(tools.test_run{action = "runners"})', TEST_RUN_CHECKS },
  { "kind_missing", 'text(tools.test_run{action = "command"})', TEST_RUN_CHECKS },
  { "kind_bad", 'text(tools.test_run{action = "parse", kind = "unit"})', TEST_RUN_CHECKS },
  { "no_runner_tests", 'text(tools.test_run{action = "command", kind = "tests"})' },
  { "no_runner_headless", 'text(tools.test_run{action = "command", kind = "headless"})' },
  { "unknown_format", 'text(tools.test_run{action = "command", kind = "tests"})',
    { runners = { { id = "tests", run = { "true" }, format = "bogus" } } } },
  { "action_bad", 'text(tools.test_run{action = "run", kind = "tests"})', TEST_RUN_CHECKS },
  { "command", 'text(tools.test_run{action = "command", kind = "tests", ' ..
    'args = {"./src/a/"}, names = {"t1"}})',
    TEST_RUN_CHECKS },
  { "command_headless", 'text(tools.test_run{action = "command", kind = "headless", seconds = 7})',
    TEST_RUN_CHECKS },
  { "parse_not_log", 'text(tools.test_run{action = "parse", kind = "tests", log = "/etc/passwd"})',
    TEST_RUN_CHECKS },
  { "parse", 'local c = json.decode(tools.test_run{action = "command", kind = "tests"})\n' ..
    'tools.bash({command = c.command}, {structured = true})\n' ..
    'text(tools.test_run{action = "parse", kind = "tests", log = c.log})', TEST_RUN_CHECKS },
  { "parse_no_rc",
    'local c = json.decode(tools.test_run{action = "command", kind = "headless"})\n' ..
    'tools.bash{command = "echo partial > \'" .. c.log .. "\'"}\n' ..
    'text(tools.test_run{action = "parse", kind = "headless", log = c.log, ' ..
    'stopped = "timed out after 1 s"})',
    TEST_RUN_CHECKS },
}
-- Each step of the parse action: a command, its bash run, then the parse of its log.
local function test_run_parse(kind, extra)
  return 'local c = json.decode(tools.test_run{action = "command", kind = "' .. kind .. '"' ..
    (extra or "") .. '})\n' ..
    'tools.bash({command = c.command}, {structured = true})\n' ..
    'text(tools.test_run{action = "parse", kind = "' .. kind .. '", log = c.log' ..
    (extra or "") .. '})'
end
local function test_runner(id, script, more)
  local r = { id = id, run = { "/bin/sh", "-c", script, "{args}" } }
  for k, v in pairs(more or {}) do r[k] = v end
  return { runners = { r } }
end
TEST_RUN_CASES[#TEST_RUN_CASES + 1] = { "parse_enrich", test_run_parse("tests"),
  test_runner("tests", "echo 'a.zig:2: error: boom'; exit 1", { format = "lines", dirs = { "src" } }),
  { ["src/a.zig"] = "pub fn main() void {\n    boom();\n}\n" } }
TEST_RUN_CASES[#TEST_RUN_CASES + 1] = { "parse_headless_enrich", test_run_parse("headless"),
  test_runner("headless", "printf 'FAIL s.txt (boom)\\n  script line 2: click: missing\\n'; exit 1"),
  { ["s.txt"] = "shot a.png\nclick ok\nwait\n" } }
TEST_RUN_CASES[#TEST_RUN_CASES + 1] = { "parse_runs_check",
  test_run_parse("tests", ', args = {"x"}, names = {"t9"}'),
  test_runner("tests", "exit 0", { format = "odin", dirs = { "src/{arg}" } }),
  { ["src/x/a.odin"] = "package x\n\nt1 :: proc() {}\n" } }
TEST_RUN_CASES[#TEST_RUN_CASES + 1] = { "parse_junit_report", test_run_parse("tests"),
  test_runner("tests", "exit 1", { format = "junit", report = "r.xml" }),
  { ["r.xml"] = '<testsuite><testcase name="t1" classname="p"><failure message="bad">' ..
    'p_test.go:3: bad</failure></testcase></testsuite>\n' } }
-- A log the parse cannot read: missing, with no read permission, a folder, a path through a
-- file, a name past the name limit, a link to itself.
local function test_run_unreadable(id, make, suffix)
  TEST_RUN_CASES[#TEST_RUN_CASES + 1] = { id,
    'local c = json.decode(tools.test_run{action = "command", kind = "tests"})\n' ..
    'c.log = c.log .. ".x"\n' ..
    (make and ('tools.bash{command = "' .. make .. ' \'" .. c.log .. "\'"}\n') or "") ..
    (suffix and ('c.log = c.log .. ' .. suffix .. '\n') or "") ..
    'text(tools.test_run{action = "parse", kind = "tests", log = c.log})', TEST_RUN_CHECKS }
end
test_run_unreadable("parse_log_missing")
test_run_unreadable("parse_log_denied", "touch \'\" .. c.log .. \"\' && chmod 000")
test_run_unreadable("parse_log_folder", "mkdir")
test_run_unreadable("parse_log_through_file", "touch", '"/y"')
test_run_unreadable("parse_log_name_long", nil, 'string.rep("n", 300)')
test_run_unreadable("parse_log_link_loop", "ln -s \'\" .. c.log .. \"\'")
for _, c in ipairs(TEST_RUN_CASES) do
  add("registry", "test_run/" .. c[1], c[2], { checks = c[3], tree = c[4] })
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
if only_part then
  local first = (only_part - 1) * PART_CASES + 1
  assert(first >= 1 and first <= #cases, "no case in part " .. only_part)
  local slice = {}
  for i = first, math.min(#cases, first + PART_CASES - 1) do slice[#slice + 1] = cases[i] end
  cases = slice
end

if path.sep == "\\" then
  print("blocked: the host does not run on Windows")
  os.exit(1)
end

-- A script run counts every byte it allocates against one bound (server/src/lua/engine.zig MEM_BOUND_FACTOR):
-- all sets with the search arms do not fit in one run. With more than one set, each set runs in its own run of this
-- script on ZIG, one after the other; this run prints their lines and fails when one of them fails. A set of more
-- than PART_CASES cases runs in parts of PART_CASES cases (--part), each in its own run, also when it is the only
-- set (--set SET). This run adds up the counts of the parts and prints one count line per set.
local SET_LINE_MS = 3600000
if not only_part and (#set_order > 1 or #cases > PART_CASES) then
  local script = absolute(arg[0] or "tools/codemode_parity.lua")
  local failed = 0
  local runs = {}
  local totals, total_order = {}, {}
  for _, set in ipairs(set_order) do
    local count = 0
    for _, c in ipairs(cases) do
      if c.set == set then count = count + 1 end
    end
    local parts = (count + PART_CASES - 1) // PART_CASES
    for part = 1, parts do runs[#runs + 1] = { set = set, part = parts > 1 and part or nil } end
  end
  for _, run in ipairs(runs) do
    local set = run.set
    local argv = { zig, "script", script, ref, zig, "--fake", fake_bin, "--known", known_file,
      "--backend", backend, "--set", set }
    if run.part then argv[#argv + 1] = "--part"; argv[#argv + 1] = tostring(run.part) end
    if out_dir then argv[#argv + 1] = "--out"; argv[#argv + 1] = out_dir end
    if record_decision then argv[#argv + 1] = "--record-known"; argv[#argv + 1] = record_decision end
    if fff_lib then argv[#argv + 1] = "--fff-lib"; argv[#argv + 1] = fff_lib end
    for i, f in ipairs(filters) do
      if set_filters[set] and set_filters[set][i] then argv[#argv + 1] = f end
    end
    local child = assert(proc.spawn(argv, { cwd = fs.cwd() }))
    local ended = false
    for _ = 1, LINES_MAX do
      local line, why = child:read_line(SET_LINE_MS)
      local name, same, known_n, differ, not_run, rest = (line or ""):match(
        "^codemode_parity (%S+): (%d+) same, (%d+) known, (%d+) differ, (%d+) not run(.*)$")
      if name then
        local t = totals[name]
        if not t then
          t = { same = 0, known = 0, differs = 0, not_run = 0, void = 0 }
          totals[name] = t
          total_order[#total_order + 1] = name
        end
        t.same, t.known = t.same + tonumber(same), t.known + tonumber(known_n)
        t.differs, t.not_run = t.differs + tonumber(differ), t.not_run + tonumber(not_run)
        t.void = t.void + (tonumber(rest:match("^, (%d+) void$") or "0"))
      elseif line then print(line)
      elseif why == "closed" then ended = true break
      else break end
    end
    if not ended then child:kill() end
    local code, why = child:wait(SET_LINE_MS)
    if code ~= 0 then
      failed = failed + 1
      io.stderr:write(("codemode_parity: the run of set %s%s ended with %s %s\n"):format(set,
        run.part and (" part " .. run.part) or "", tostring(code), tostring(why)))
      io.stderr:write(child:stderr())
    end
  end
  for _, name in ipairs(total_order) do
    local c = totals[name]
    print(("codemode_parity %s: %d same, %d known, %d differ, %d not run%s"):format(name, c.same, c.known,
      c.differs, c.not_run, name:find("@", 1, true) and (", " .. c.void .. " void") or ""))
  end
  os.exit(failed == 0 and 0 or 1)
end

-- A short root leaves room for the Unix socket path.
if out_dir then
  assert(safe_root.check(out_dir, nil))
  assert(not fs.exists(path.join(out_dir, ".git")), "refuse output in a Git repository")
end
local temp = proc.run({ "/usr/bin/mktemp", "-d", "/tmp/yh.XXXXXXXX" }, { timeout = 10 })
assert(temp.ok, "cannot create a private parity root: " .. tostring(temp.stderr))
local base = assert(temp.stdout:match("^(/tmp/yh%.%w+)%s*$"))
local real_base = proc.run({ "/bin/pwd", "-P" }, { cwd = base }).stdout:gsub("%s+$", "")
assert(real_base == base or real_base == "/private" .. base, "not a private /tmp root: " .. real_base)
assert(safe_root.check(real_base, nil))

-- Each `from` that no name byte follows becomes `to`: the folder ".../r" in ".../rules.tsv" stays.
local function replace_plain(text, from, to)
  if from == "" then return text end
  local parts, start, at = {}, 1, 1
  for _ = 1, #text + 1 do
    local i, j = text:find(from, at, true)
    if not i then break end
    at = j + 1
    if not text:sub(j + 1, j + 1):match("[%w_.%-]") then
      parts[#parts + 1] = text:sub(start, i - 1)
      parts[#parts + 1] = to
      start = j + 1
    end
  end
  parts[#parts + 1] = text:sub(start)
  return table.concat(parts)
end

-- The values of the run's machine and clock, the same in neither arm: a worker id yw_HEX16 becomes yw_ID, a scout
-- evidence id sN-XX becomes sN-ID, the elapsed time of a wait_for{pid=} row becomes ELAPSED, the seconds of a wait that
-- timed out and a duration of minutes and seconds become N and DURATION, and the process tables of
-- procs{} (the processes of this machine, which come and go between the two arms) become one PROCESS ROWS: the text
-- from the first table head to the end of the last process row, with their JSON items and any cut notice inside.
local PROCESS_HEAD = "    pid    ppid      elapsed       rss  command"
local function machine_values(text)
  text = text:gsub("yw_%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x", "yw_ID")
  text = text:gsub("%f[%w]s(%d+)%-%l%l%f[^%w]", "s%1-ID")
  text = text:gsub("\n( +%d+ )[%d:%-]*%d:%d%d ", "\n%1ELAPSED ")
  -- A wait that ends at its timeout: the seconds and the duration of the command it ran.
  text = text:gsub("not found in %d+ s", "not found in N s"):gsub('"reason":"timeout","seconds":%d+',
    '"reason":"timeout","seconds":N'):gsub(" · %d+m %d+s%]", " · DURATION]")
  local first = text:find(PROCESS_HEAD, 1, true)
  if not first then return text end
  local last, at = nil, first
  for _ = 1, #text do
    local _, j = text:find(" KB  ", at, true)
    if not j then break end
    last, at = j, j + 1
  end
  if not last then return text end
  -- A row in plain text ends at its newline: its command can hold a raw quote (a process argument with JSON in it).
  -- A row inside a JSON string (it starts after an escaped newline) ends at an escaped newline or at the quote that
  -- ends the string; a quote of its command is escaped there.
  local row_start = 0
  for k = last, 2, -1 do
    local c = text:sub(k, k)
    if c == "\n" then break end
    if c == "n" and text:sub(k - 1, k - 1) == "\\" then row_start = k break end
  end
  local in_json = row_start > 0
  local stop = last
  while stop < #text do
    local c = text:sub(stop + 1, stop + 1)
    if c == "\n" then break end
    if in_json and (c == '"' or text:sub(stop + 1, stop + 2) == "\\n") then break end
    stop = stop + ((in_json and c == "\\") and 2 or 1)
  end
  return text:sub(1, first - 1) .. "PROCESS ROWS" .. text:sub(stop + 1)
end

-- The run's own values out, as the golden test does: each form of the repository folder becomes ROOT, each form of
-- the private HOME (a language server error names its checks.json) HOME, a duration " N ms", a spill path (from the
-- space before "/ymir-out/" to the next space or newline) SPILL.
local function normal(text, roots, homes)
  for _, r in ipairs(roots) do text = replace_plain(text, r, "ROOT") end
  for _, h in ipairs(homes or {}) do text = replace_plain(text, h, "HOME") end
  text = text:gsub(" %d+ ms", " N ms")
  -- A table's address and the random nonce of a notice differ on each run.
  text = text:gsub("table: 0x%x+", "table: ADDR")
  text = text:gsub("%[ymir #%x+%]", "[ymir #NONCE]"):gsub("without #%x+ ", "without #NONCE ")
  text = text:gsub("(%[ymir %a+ #)%x+%]", "%1NONCE]")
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
  return machine_values(table.concat(parts))
end

local function git(home, tmp, repo, ...)
  local date = "2000-01-01T00:00:00Z"
  local argv = { "/usr/bin/env", "-i", ENV_PATH, "GIT_CONFIG_NOSYSTEM=1",
    "HOME=" .. home, "TMPDIR=" .. tmp, "GIT_AUTHOR_DATE=" .. date,
    "GIT_COMMITTER_DATE=" .. date, "git", "-C", repo, "-c", "user.name=ymir", "-c",
    "user.email=ymir@example.com", "-c", "commit.gpgsign=false" }
  for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
  local r = proc.run(argv, { cwd = repo, timeout = 60 })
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

-- The provider texts of the codemode calls: each tool message, by its tool_call_id and text, in the order of the
-- first logged request that has it. A fold drops earlier tool messages from the later requests, so the last request
-- alone does not hold them all. A request with one of the test prompts belongs to the parent;
-- ignore the child's separate results. Call ids can repeat, so the text tells them apart.
local function provider_texts(log, prompts)
  local data = fs.read(log)
  if not data then return nil, "the fake provider logged no request" end
  local found, slot = {}, {}
  for line in data:gmatch("[^\n]+") do
    if line:find('"role":"tool"', 1, true) then
      local ok, body = pcall(json.decode, line)
      if ok and type(body) == "table" and type(body.messages) == "table" then
        local parent = false
        for _, m in ipairs(body.messages) do
          if type(m) == "table" and m.role == "user" and prompts[content_text(m.content)] then
            parent = true
            break
          end
        end
        if parent then
          for _, m in ipairs(body.messages) do
            if type(m) == "table" and m.role == "tool" then
              local text = content_text(m.content)
              local key = tostring(m.tool_call_id) .. "\0" .. tostring(text)
              if not slot[key] then
                found[#found + 1] = text
                slot[key] = #found
              end
            end
          end
        end
      end
    end
  end
  if #found == 0 then return nil, "no parent request holds the tool result" end
  return found
end

-- The description of the codemode tool in the first logged request that has tools.
local function description_text(log)
  local data = fs.read(log)
  if not data then return nil, "the fake provider logged no request" end
  for line in data:gmatch("[^\n]+") do
    local ok, body = pcall(json.decode, line)
    if ok and type(body) == "table" and type(body.tools) == "table" then
      for _, t in ipairs(body.tools) do
        local f = type(t) == "table" and (t["function"] or t) or {}
        if f.name == "codemode" and type(f.description) == "string" then return f.description end
      end
    end
  end
  return nil, "no request has the codemode tool"
end

-- The cost proxies of a run from its provider log: requests; tool-result bytes the model saw (each distinct tool
-- message once); repeated reads (read calls of a path read before, in the code of the codemode calls); prefix changes
-- (a request of a conversation whose messages do not start with the messages of the conversation's last request).
-- A conversation is the requests with the same first user message.
-- With an effect file (the restart scenario) it also counts model switches, lines of the effect file and
-- completion notices in the parent's requests. The fake provider logs requests, not answers: usage and cost
-- are unknown, not zero.
local function cost_of(log, effect)
  local m = { requests = 0, tool_result_bytes = 0, repeated_reads = 0, prefix_changes = 0, conversations = 0 }
  local model, notices = nil, {}
  if effect then
    m.model_switches, m.usage, m.parent_notices = 0, "unknown", 0
    m.tool_effects = select(2, (fs.read(effect) or ""):gsub("\n", ""))
  end
  local seen_tool, seen_call, read_paths, last = {}, {}, {}, {}
  for line in (fs.read(log) or ""):gmatch("[^\n]+") do
    local ok, body = pcall(json.decode, line)
    if ok and type(body) == "table" and type(body.messages) == "table" then
      m.requests = m.requests + 1
      if effect then
        if model ~= nil and body.model ~= model then m.model_switches = m.model_switches + 1 end
        model = body.model
      end
      local encoded, key, request_notices = {}, nil, 0
      for _, msg in ipairs(body.messages) do
        encoded[#encoded + 1] = json.encode(msg)
        if not key and msg.role == "user" then key = content_text(msg.content) or "" end
        local said = msg.role == "user" and content_text(msg.content) or ""
        if effect and key and key:find(PROMPT, 1, true) and said:find("[ymir_worker completed]", 1, true) then
          request_notices = request_notices + 1
          notices[said] = true
        end
        if msg.role == "tool" then
          local t = content_text(msg.content) or ""
          local id = tostring(msg.tool_call_id) .. "\0" .. t
          if not seen_tool[id] then
            seen_tool[id] = true
            m.tool_result_bytes = m.tool_result_bytes + #t
          end
        end
        for _, call in ipairs(type(msg.tool_calls) == "table" and msg.tool_calls or {}) do
          local f = type(call) == "table" and call["function"] or {}
          local id = tostring(call.id) .. "\0" .. tostring(f.arguments)
          if not seen_call[id] then
            seen_call[id] = true
            for p in tostring(f.arguments):gmatch('read%s*{%s*path%s*=%s*\\?"([^"\\]+)') do
              if read_paths[p] then m.repeated_reads = m.repeated_reads + 1 end
              read_paths[p] = true
            end
          end
        end
      end
      if effect then m.parent_notices = math.max(m.parent_notices, request_notices) end
      key = key or ""
      local before = last[key]
      if not before then
        m.conversations = m.conversations + 1
      else
        for i, e in ipairs(before) do
          if encoded[i] ~= e then
            m.prefix_changes = m.prefix_changes + 1
            break
          end
        end
      end
      last[key] = encoded
    end
  end
  if effect then
    local distinct = 0
    for _ in pairs(notices) do distinct = distinct + 1 end
    m.parent_notices = math.max(m.parent_notices, distinct)
  end
  return m
end

-- Whether the child's first logged request holds `evidence`; nil until its request arrives.
local function child_holds(log, marker, evidence)
  for line in (fs.read(log) or ""):gmatch("[^\n]+") do
    local ok, body = pcall(json.decode, line)
    if ok and type(body) == "table" and type(body.messages) == "table" then
      for _, m in ipairs(body.messages) do
        if type(m) == "table" and m.role == "user" then
          local t = content_text(m.content) or ""
          if t:find(marker, 1, true) then return line:find(evidence, 1, true) ~= nil end
          break
        end
      end
    end
  end
  return nil
end

-- The user text of call `i`: the fake provider's rule for that call matches it and no other call's text.
local function mark(i)
  return i == 1 and PROMPT or ("YMIR-PARITY-CALL-%d"):format(i)
end

-- The user text of call `i` of a case: the case's request (the explore block reads its names) before the mark.
local function turn_text(case, i)
  return case.prompt and (case.prompt .. " " .. mark(i)) or mark(i)
end

-- Reject overflow at the producer. pipefail alone cannot distinguish pgrep's no-match
-- status from an output limit, so check the two pipeline statuses separately.
local ROWS_MAX, BYTES_MAX = 64, 65536
local bounded_lookup = [[
export LC_ALL=C
rows=$1 bytes=$2; shift 2
if [ "$1" = ps ]; then
  # Include the shell so that a target that just exited is not a ps failure.
  set -- /bin/ps -ww -p "$2,$$" -o pid=,pgid=,command=
fi
"$@" | /usr/bin/awk -v rows="$rows" -v bytes="$bytes" -v shell="$$" '
  { n += length($0) + 1; if (NR > rows || n > bytes) exit 2; if ($1 != shell) print }'
status=("${PIPESTATUS[@]}")
[ "${status[1]}" -eq 0 ] || exit 2
if [ "$1" = /usr/bin/pgrep ] && [ "${status[0]}" -eq 1 ]; then exit 0; fi
exit "${status[0]}"
]]
local function lookup(...)
  local r = proc.run({ "/bin/bash", "-c", bounded_lookup, "lookup",
    tostring(ROWS_MAX), tostring(BYTES_MAX), ... }, { timeout = 5 })
  if not r.ok or r.truncated or r.stderr ~= "" then return nil, "arm process lookup failed" end
  return r.stdout
end

local function procs_in(dir)
  -- The dot is the only ERE metacharacter in the guarded arm path. The resulting
  -- pattern cannot match the lookup shell's argv. pgrep excludes its own pid.
  local pattern = (dir .. "/"):gsub("%.", "[.]")
  return lookup("/usr/bin/pgrep", "-f", pattern)
end

-- A worker can outlive its host and write into the next arm's repository.
local KILL_WAIT_S = 5
local function end_leftovers(dir)
  local pids, why = procs_in(dir)
  if not pids then return nil, why end
  if pids == "" then return true end
  for pid in pids:gmatch("[^\n]+") do
    if not pid:match("^%d+$") or tonumber(pid) <= 1 then return nil, "invalid arm pid" end
    local row, err = lookup("ps", pid)
    if not row then return nil, err end
    if row ~= "" then
      local id, group, cmd = row:match("^%s*(%d+)%s+(%d+)%s+([^\n]*)\n$")
      if id ~= pid then return nil, "invalid arm process row" end
      if cmd:find(dir .. "/", 1, true) then
        local target = pid
        if id == group then
          -- Do not signal an unverified member of a shared group.
          local members, reason = lookup("/usr/bin/pgrep", "-g", group, ".*")
          if not members then return nil, reason end
          if members == pid .. "\n" then target = "-" .. group end
        end
        proc.run({ "/bin/kill", "-KILL", "--", target }, { timeout = 5 })
      end
    end
  end
  local deadline = time.now() + KILL_WAIT_S
  repeat
    pids, why = procs_in(dir)
    if not pids then return nil, why end
    if pids == "" then return true end
    time.sleep(0.05)
  until time.now() >= deadline
  return nil, "processes of the arm still run"
end

-- One case on one binary in `dir`: { text, is_error } or nil and why it did not run.
local function run_arm(bin, case, dir)
  local home, state, repo, tmp = path.join(dir, "h"), path.join(dir, "s"), path.join(dir, "r"), path.join(dir, "t")
  local listen = path.join(dir, "l")
  local zig_socket = path.join(listen, "server.sock")
  local rules, log = path.join(dir, "rules.tsv"), path.join(dir, "provider.log")
  local effect = case.restart and path.join(tmp, "effect.txt") or nil
  local function guard(project, ...)
    assert(safe_root.check(dir, project, repo, home, state, tmp, listen, zig_socket, ...))
  end
  guard(nil)
  for _, d in ipairs({ home, state, repo, tmp }) do assert(fs.mkdir(d)) end
  for name, text in pairs(case.tree or tree) do
    local file = path.join(repo, name)
    guard(nil, file)
    assert(fs.mkdir(path.dir(file)))
    assert(fs.write(file, text))
  end
  guard(nil)
  git(home, tmp, repo, "init", "-q", "--template=", "-b", "main")
  guard(repo, rules, log)
  git(home, tmp, repo, "add", "-A")
  git(home, tmp, repo, "commit", "-q", "-m", "init")

  local codes = type(case.code) == "table" and case.code or { case.code }
  local rule_lines, prompts = {}, {}
  for i, code in ipairs(codes) do
    local prompt = turn_text(case, i)
    prompts[prompt] = true
    rule_lines[i] = ("user\t%s\tcodemode\t%s\n"):format(prompt, json.encode({ language = "lua", code = code }))
  end
  for _, line in ipairs(case.rules or {}) do rule_lines[#rule_lines + 1] = line .. "\n" end
  assert(fs.write(rules, table.concat(rule_lines)))
  local checks_file
  if case.checks then
    -- Supply user configuration without changing the project's trust.
    checks_file = path.join(state, "checks.json")
    guard(repo, checks_file)
    assert(fs.write(checks_file, json.encode(case.checks)))
  end
  local handles = {}
  local conn
  local function stop()
    if conn then conn:close() end
    for i = #handles, 1, -1 do handles[i]:kill() end
  end
  local ok, result, why = pcall(function()
    -- The fake provider ends when its stdin closes: a terminal keeps it open.
    local env_path = case.arm == "rg" and ("PATH=" .. RG_DIR .. ":" .. ENV_PATH:sub(6)) or ENV_PATH
    local clean = { "/usr/bin/env", "-i", env_path, "GIT_CONFIG_NOSYSTEM=1",
      "YMIR_PROC_HARNESS=" .. assert(safe_root.harness()),
      "HOME=" .. home, "TMPDIR=" .. tmp, "YMIR_STATE_DIR=" .. state }
    if checks_file then clean[#clean + 1] = "YMIR_CHECKS_FILE=" .. checks_file end
    if case.arm then
      clean[#clean + 1] = "YMIR_SEARCH=" .. ARMS[case.arm][bin == ref and "ref" or "zig"]
      if case.arm == "fff" then clean[#clean + 1] = "YMIR_FFF_LIB=" .. fff_lib end
    end
    local function cmd(...)
      local argv = { table.unpack(clean) }
      for _, word in ipairs({ ... }) do argv[#argv + 1] = word end
      return argv
    end
    guard(repo, rules, log)
    local fake_args = cmd(fake_bin, "--rules", rules, "--log", log, "--text", "done")
    if case.restart then
      -- The first answer delta must not finish the worker before the log poll sees its result.
      for _, arg in ipairs({ "--deltas", "2", "--delay", "250" }) do
        fake_args[#fake_args + 1] = arg
      end
    end
    local fake = assert(pty.spawn(fake_args, { cols = 200, rows = 5, cwd = repo }))
    handles[#handles + 1] = fake
    if not fake:wait_for("/v1", READY_MS) then return nil, "the fake provider did not start: " .. fake:screen() end
    local url = assert(fake:screen():match("http://127%.0%.0%.1:%d+/v1"))
    local host
    -- A second start uses the same private state.
    local function start_host()
      guard(repo)
      host = assert(proc.spawn(cmd("YMIR_PROVIDER_FAKE_URL=" .. url,
        "YMIR_PROVIDER_FAKE_MODELS=m", "YMIR_MODEL=fake/m", "YMIR_TOOLS=all",
        bin, "--host", "--listen", "unix:" .. listen, "--state", state), { cwd = repo }))
      handles[#handles + 1] = host
      local ready = host:read_line(READY_MS)
      local socket = ready and ready:match("^ready unix:(%S+)$")
      if socket ~= listen and socket ~= zig_socket then
        return nil, "the host did not start: " .. tostring(ready) .. " " .. host:stderr()
      end
      guard(repo, socket)
      conn = assert(sock.connect(socket))
      return true
    end
    local started, start_error = start_host()
    if not started then return nil, start_error end
    local id = 0
    local events = {}
    local asked
    local turns, done, seq = 0, nil, 0
    local page_case = case.name == "io_read_three_pieces"
    local function fingerprint(bytes)
      local file = path.join(tmp, "piece-digest.bin")
      guard(repo, file)
      assert(fs.write(file, bytes))
      return #bytes .. ":" .. assert(fs.sha256(file))
    end
    local read_calls, receipts, next_read = {}, {}, 0
    local function take(line)
      local page_digest
      -- Decode the output alone when the complete frame exceeds the script JSON limit.
      -- Only the two full ASCII pages can produce a frame this large in this fixture.
      local large = page_case and #line > 1048576
      if large then
        local at = assert(line:find('"output":"', 1, true)) + #'"output":'
        local last = assert(line:find('"', at + 1, true))
        local output = json.decode(line:sub(at, last))
        local newline = assert(output:find("\n", 1, true))
        local header, bytes = output:sub(1, newline), output:sub(newline + 1)
        assert(header == "2097025\n" and #bytes == 1048512)
        page_digest = fingerprint(bytes)
        line = line:sub(1, at - 1) .. json.encode(header) .. line:sub(last + 1)
      end
      local m = json.decode(line)
      if large then
        assert(m.method == "event" and m.params.type == "item.completed")
        assert(m.params.data.data.tool == "read", "expected a nested read page")
      end
      if m.method == "event" then
        local e, item = m.params, m.params.data
        if page_case and (e.type == "item.started" or e.type == "item.completed") and
          item.kind == "tool_call" and item.data.tool == "read" then
          if e.type == "item.started" then
            next_read = next_read + 1
            read_calls[item.id] = { offset = assert(item.data.args.byte) }
          else
            local call = assert(read_calls[item.id], "read completion without start")
            local output = item.data.output
            if type(output) == "string" then
              local split = assert(output:find("\n", 1, true))
              assert(output:sub(1, split) == "2097025\n")
              page_digest = page_digest or fingerprint(output:sub(split + 1))
            end
            receipts[#receipts + 1] = { offset = call.offset, digest = page_digest }
          end
        end
        events[#events + 1] = m.params
        if type(m.params.seq) == "number" and m.params.seq > seq then seq = m.params.seq end
        if m.params.type == "turn.completed" then
          turns = turns + 1
          done = m.params
        end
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
    local function hello()
      call("initialize", { protocol_version = 1, client_info = { name = "codemode_parity", version = "0" } })
      assert(conn:send(json.encode({ jsonrpc = "2.0", method = "initialized", params = {} })))
    end
    hello()
    local created = call("session/create", { root = repo })
    local session = type(created.session) == "table" and created.session.id or created.session
    call("session/subscribe", { session = session, after_seq = 0 })
    for n = 1, #codes do
      local before = turns
      call("turn/start", { session = session, input = { text = turn_text(case, n) } })
      local deadline = time.now() + TURN_MS / 1000
      for _ = 1, LINES_MAX do
        if turns > before then break end
        local left = math.floor((deadline - time.now()) * 1000)
        if left <= 0 then break end
        local line = conn:recv(math.min(left, RECV_MS))
        if line then take(line) end
      end
      if turns <= before then
        return nil, ("no turn.completed for call %d in %d s%s"):format(n, TURN_MS // 1000,
          asked and (" (the server asked " .. asked .. ")") or "")
      end
      local wire = case.wire and case.wire[n]
      if wire == "restart" then
        -- The worker can write in its temp folder, not in HOME. Wait for both its effect and its result.
        guard(repo, effect)
        local worker_prompt = { [RESTART_TASK] = true }
        local wait_end = time.now() + TURN_MS / 1000
        local ready
        repeat
          ready = fs.exists(effect) and provider_texts(log, worker_prompt)
          if not ready then time.sleep(0.05) end
        until ready or time.now() >= wait_end
        if not ready then return nil, "the worker's effect and result did not arrive before the restart" end
        if cost_of(log, effect).parent_notices > 0 then
          return nil, "the parent took the completion notice before the restart"
        end
        host:kill()
        conn:close()
        conn = nil
        local again, again_error = start_host()
        if not again then return nil, "restart: " .. tostring(again_error) end
        hello()
        -- The reference host finds a stored session after its restart by the call's project root.
        call("session/subscribe", { session = session, after_seq = seq, root = bin == ref and repo or nil })
      elseif wire == "reopen" then
        -- A new host on the same state: what the session kept must come back from disk.
        host:kill()
        conn:close()
        conn = nil
        local again, again_error = start_host()
        if not again then return nil, "reopen: " .. tostring(again_error) end
        hello()
        call("session/subscribe", { session = session, after_seq = seq, root = bin == ref and repo or nil })
      elseif wire then
        call(wire, { session = session })
      end
    end
    -- The codemode items in order; an item that completes again replaces its earlier state.
    local items, slot = {}, {}
    for _, e in ipairs(events) do
      if e.type == "item.completed" and e.data.kind == "tool_call" and e.data.data.tool == "codemode" then
        local key = e.data.id
        if key == nil or not slot[key] then
          items[#items + 1] = e.data
          if key ~= nil then slot[key] = #items end
        else
          items[slot[key]] = e.data
        end
      end
    end
    -- The search calls inside the codemode calls: the backend each one names in its result, once per item.
    local calls, seen_call = {}, {}
    for _, e in ipairs(events) do
      local d = e.type == "item.completed" and e.data.kind == "tool_call" and e.data.data or nil
      if d and d.tool ~= "codemode" and not seen_call[e.data.id] then
        local r = type(d.result) == "table" and d.result or {}
        if type(r.search) == "string" then
          seen_call[e.data.id] = true
          calls[#calls + 1] = { tool = d.tool, search = r.search, wanted = r.wanted }
        elseif d.tool == "grep" or d.tool == "find" or d.tool == "scout" then
          seen_call[e.data.id] = true
          calls[#calls + 1] = { tool = d.tool }
        end
      end
    end
    guard(repo, log)
    if #items == 0 then return nil, "no codemode tool item (turn " .. tostring(done.data.status) .. ")" end
    if case.kind == "cost" then
      local m = cost_of(log, effect)
      local failed = {}
      if case.restart then
        -- The notice can start its own parent turn if the resumed turn already ended.
        local deadline = time.now() + READY_MS / 1000
        while m.parent_notices == 0 and time.now() < deadline do
          time.sleep(0.05)
          m = cost_of(log, effect)
        end
        for _, key in ipairs({ "tool_effects", "parent_notices" }) do
          if m[key] ~= 1 then failed[#failed + 1] = ("%s: wanted 1, got %d"):format(key, m[key]) end
        end
      end
      m.logical_turns = turns
      return { text = json.encode(m), cost = m, is_error = false, failed = failed, calls = calls }
    end
    if case.kind == "description" then
      local text, missing = description_text(log)
      if not text then return nil, missing end
      return { text = normal(text, { repo }), is_error = false, failed = {}, calls = calls }
    end
    local texts, missing = provider_texts(log, prompts)
    if not texts then return nil, missing end
    if #texts ~= #items or #items ~= #codes then
      return nil, ("%d codes, %d codemode items, %d tool results"):format(#codes, #items, #texts)
    end
    local parts, is_error = {}, false
    for k, item in ipairs(items) do
      is_error = item.status == "failed" or type(item.data.error) == "string"
      if #codes > 1 then parts[#parts + 1] = ("--- call %d is_error=%s ---\n"):format(k, tostring(is_error)) end
      parts[#parts + 1] = texts[k]
      if #codes > 1 then parts[#parts + 1] = "\n" end
    end
    local private = "^" .. real_base:gsub("%p", "%%%0")
    local text = table.concat(parts)
    if case.name == "bash_data_job" then
      local spill = text:match('"spill":"([^"]+)"')
      if spill then text = replace_plain(text, spill, "SPILL") end
      text = text:gsub('"ms":%d+', '"ms":0'):gsub(" · %d+ ms · ", " · N ms · ")
      text = text:gsub("%(pid %d+%)", "(pid PID)")
    else
      text = normal(text, { repo, (repo:gsub(private, base)) },
        { home, (home:gsub(private, base)) })
    end
    -- The state assertions of the case on this arm: each one that fails is a line.
    local failed = {}
    if case.name == "os_remove" and fs.exists(path.join(repo, "f")) then
      failed[#failed + 1] = "removed file still exists"
    end
    if page_case then
      assert(next_read == 3 and #receipts == 3, "incomplete read item sequence")
      -- Each arm on its own: the read completions as a set, sorted by offset, each with its
      -- offset and the digest of the fixture bytes at that offset, independent of the Lua text.
      -- The completion order is not checked: the reference completes these reads in the
      -- order 3, 1, 2, and the order can change from run to run.
      table.sort(receipts, function(a, b) return a.offset < b.offset end)
      local bytes, rows = case.tree["pages.bin"], {}
      for i = 1, 3 do
        local offset = (i - 1) * 1048512
        local piece = bytes:sub(offset + 1, offset + 1048512)
        local got = receipts[i].offset .. ":" .. (receipts[i].digest or "no output")
        local want = offset .. ":" .. fingerprint(piece)
        if receipts[i].offset ~= offset or
          (receipts[i].digest and receipts[i].digest ~= fingerprint(piece)) then
          failed[#failed + 1] = ("read completion at %d is %s; want %s"):format(offset, got, want)
        end
        rows[i] = got
      end
      text = text .. "\nread completions: " .. table.concat(rows, ", ")
      -- Both Lua receivers report lossless runs after checking every byte, including NUL.
      for i, size, value in text:gmatch("piece (%d+):(%d+):(%d+)") do
        local count, byte = tonumber(size), tonumber(value)
        assert(count <= 1048512 and byte <= 255)
        text = text .. "\npage " .. i .. " " .. fingerprint(string.rep(string.char(byte), count))
      end
    end
    for _, w in ipairs(case.want or {}) do
      if not text:find(w, 1, true) then failed[#failed + 1] = ("the text has no %q"):format(w) end
    end
    if case.child then
      -- The parent's turn can finish before the child's first provider request.
      local marker, evidence = table.unpack(case.child)
      local deadline = time.now() + READY_MS / 1000
      local has_evidence = child_holds(log, marker, evidence)
      while has_evidence == nil and time.now() < deadline do
        time.sleep(0.05)
        has_evidence = child_holds(log, marker, evidence)
      end
      if not has_evidence then
        failed[#failed + 1] = ("the first request of the child %q does not hold %q"):format(marker, evidence)
      end
    end
    return { text = text, is_error = is_error, failed = failed, calls = calls }
  end)
  stop()
  local ended, left = end_leftovers(dir)
  if not ended then return nil, left end
  if case.name == "start_worktree" or case.name == "plan_fan_out" then
    print(("cleanup  %s %s: no arm processes remain"):format(
      case.name, bin == ref and "ref" or "zig"))
  end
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
  local name = (case.name .. (case.arm and ("@" .. case.arm) or "")):gsub("[^%w_.@-]", "_")
  local file = path.join(out_dir, ("%s_%s.%s.txt"):format(case.set, name, arm))
  assert(safe_root.check(out_dir, nil, file))
  assert(not fs.exists(path.join(out_dir, ".git")), "refuse output in a Git repository")
  assert(not fs.exists(file), "output must be new: " .. file)
  assert(fs.mkdir(out_dir))
  assert(fs.write(file, text))
end

-- The reference line ranges identify the assertions in docs/parity/provider-assertions.md.
-- Without an explicit replacement, require the complete live reference row, including errors.
local function case_43_rows()
  local rows = {}
  local function row(name, first, last)
    rows[#rows + 1] = {name=name, first=first, last=last,
      source=("live reference R%d-%d"):format(first, last)}
  end
  row("o1",1,2); row("o2",3,4); row("o3",5,5); row("o4",6,6)
  row("r1",7,8); row("r2",9,10); row("r3",11,11); row("r4",12,12)
  for i = 1, 7 do row("s" .. i, 12 + i, 12 + i) end
  row("g1",20,25); row("g2",26,26); row("g3",27,27)
  row("g4",28,32)
  row("g5",33,33); row("g6",34,34); row("g7",35,40)
  row("d1",41,41); row("d2",42,42); row("q1",43,44); row("q2",45,46)
  row("q3",47,49)
  row("q4",50,50); row("q5",51,53); row("q6",54,54)
  for i = 1, 5 do row("l" .. i, 54 + i, 54 + i) end
  row("l6",60,60)
  row("l7",61,62)
  row("w1",63,63); row("w2",64,64)
  row("w3",65,65)
  row("w4",66,66); row("w5",67,67)
  for i = 1, 7 do row("c" .. i, 67 + i, 67 + i) end
  row("separator",75,75)
  -- The live reference has no shell rows for the internal stack reads.
  row("trace header",76,76)
  for i = 77, 88 do row("retained call R" .. i, i, i) end
  row("balance",89,89); row("verification",90,90); row("guide",91,91)
  return rows
end

-- Recognize the starts printed by the case scripts, not a prefix of an expected value.
-- Preserve continuations, blank lines and the final byte. A missing or extra row fails.
local function provider_rows(s)
  local physical, rows, first = {}, {}, 1
  for line in (s .. "\n"):gmatch("([^\n]*)\n") do
    assert(#physical < LINES_MAX, "too many provider lines")
    physical[#physical + 1] = line
  end
  local function finish(last)
    rows[#rows + 1] = {first=first, last=last, text=table.concat(physical, "\n", first, last)}
    first = last + 1
  end
  local trace = false
  for i = 2, #physical do
    local line = physical[i]
    if line:match("^trace%[") then trace = true end
    if trace or line:match("^%S+ true ") or line:match("^%S+ false ") or
        line:match("^%[ymir guide%]") or (line == "" and (physical[i+1] or ""):match("^trace%[")) then
      finish(i-1)
    end
  end
  finish(#physical)
  return rows
end

local function compare_rows(id, ref, zig)
  local spec
  if id == "vm/42" then spec = json.decode(assert(fs.read("tools/parity_vm42.json")))
  else spec = case_43_rows() end
  local reference, candidate = provider_rows(ref.text), provider_rows(zig.text)
  local ok = not ref.is_error and not zig.is_error
  print(("%s %s is_error: reference=%s candidate=%s expected=false"):format(
    ok and "pass" or "FAIL", id, tostring(ref.is_error), tostring(zig.is_error)))
  for i, test in ipairs(spec) do
    local from = reference[i]
    local aligned = from and from.first == test.first and from.last == test.last
    local expected = aligned and from.text
    local actual = candidate[i] and candidate[i].text
    local pass = aligned and expected ~= nil and actual == expected
    print(("%s %s %s: %s"):format(pass and "pass" or "FAIL", id, test.name, test.source))
    if not pass then
      ok = false
      if not aligned then print(("  reference row does not cover R%d-%d"):format(test.first, test.last)) end
      if expected and actual then
        local at = first_difference(expected, actual)
        if at then print(("  byte %d: expected %q, got %q"):format(at, window(expected, at), window(actual, at))) end
      end
    end
  end
  if #reference ~= #spec or #candidate ~= #spec then
    print(("FAIL %s coverage: reference %d/%d rows; candidate %d/%d rows"):format(
      id, #reference, #spec, #candidate, #spec))
    ok = false
  end
  return ok
end

-- The known records by case id.
local known = {}
if fs.exists(known_file) then
  for _, line in ipairs(lines_of(known_file)) do
    local v = json.decode(line)
    assert(v.id and v.decision and v.ref and v.zig, known_file .. ": a record needs id, decision, ref and zig")
    known[v.id] = v
  end
end
local recorded = 0

-- The search calls of one binary in a line: each call's backend, "-" when it names none.
local function backends_of(calls)
  local parts = {}
  for _, c in ipairs(calls) do
    if not c.search then parts[#parts + 1] = c.tool .. ":-"
    elseif c.wanted then parts[#parts + 1] = ("%s(wanted %s)"):format(c.search, tostring(c.wanted))
    else parts[#parts + 1] = c.search end
  end
  return #parts == 0 and "none" or table.concat(parts, ",")
end
-- "void" when a call fell back from the arm (its result has "wanted"), "ok" when the arm answered a call, "routed"
-- when only other backends answered without a fallback (fff declines find, one file and some patterns), "none" when
-- no call names a backend.
local function arm_state(arm, calls)
  local answered, other = false, false
  for _, c in ipairs(calls) do
    if c.wanted then return "void" end
    if c.search == ARMS[arm].answered then answered = true
    elseif c.search then other = true end
  end
  if answered then return "ok" end
  return other and "routed" or "none"
end

local counts = {}
local sets = {}
local bad = 0
for index, case in ipairs(cases) do
  local set = case.arm and (case.set .. "@" .. case.arm) or case.set
  if not counts[set] then
    counts[set] = { same = 0, differs = 0, not_run = 0, known = 0, void = 0 }
    sets[#sets + 1] = set
  end
  local count = counts[set]
  local id = case.set .. "/" .. case.name .. (case.arm and ("@" .. case.arm) or "")
  local dir = path.join(real_base, tostring(index))
  local got, why = {}, {}
  for _, arm in ipairs({ { "ref", ref }, { "zig", zig } }) do
    assert(safe_root.check(real_base, nil, dir))
    if fs.exists(dir) then assert(fs.remove_tree(dir)) end
    got[arm[1]], why[arm[1]] = run_arm(arm[2], case, dir)
  end
  assert(safe_root.check(real_base, nil, dir))
  if fs.exists(dir) then assert(fs.remove_tree(dir)) end
  if not got.ref or not got.zig then
    count.not_run = count.not_run + 1
    bad = bad + 1
    print(("not run  %s: %s"):format(id, (not got.ref) and ("ref: " .. tostring(why.ref)) or ("zig: " .. tostring(why.zig))))
    if got.ref then keep(case, "ref", got.ref.text) end
    if got.zig then keep(case, "zig", got.zig.text) end
  else
    local at = first_difference(got.ref.text, got.zig.text)
    local rows_ok = true
    if id == "vm/42" or id == "vm/43" then rows_ok = compare_rows(id, got.ref, got.zig) end
    if case.kind == "cost" then
      print(("cost     %s: ref %s zig %s"):format(id, got.ref.text, got.zig.text))
    end
    local agree = rows_ok and not at and got.ref.is_error == got.zig.is_error
    local ref_arm, zig_arm
    if case.arm then
      ref_arm, zig_arm = arm_state(case.arm, got.ref.calls), arm_state(case.arm, got.zig.calls)
      print(("backend  %s: ref %s zig %s"):format(id, backends_of(got.ref.calls), backends_of(got.zig.calls)))
    end
    if ref_arm == "void" or zig_arm == "void" then
      count.void = count.void + 1
      bad = bad + 1
      print(("void     %s: a call fell back from the %s arm (ref %s, zig %s)"):format(id, case.arm, ref_arm,
        zig_arm))
      keep(case, "ref", got.ref.text)
      keep(case, "zig", got.zig.text)
    elseif ref_arm ~= zig_arm then
      count.differs = count.differs + 1
      bad = bad + 1
      print(("differs  %s: the binaries name other backends (ref %s, zig %s)%s"):format(id, ref_arm,
        zig_arm, at and (", first text difference at byte " .. at) or ""))
      keep(case, "ref", got.ref.text)
      keep(case, "zig", got.zig.text)
    elseif #got.ref.failed + #got.zig.failed > 0 then
      count.differs = count.differs + 1
      bad = bad + 1
      print(("differs  %s: a state assertion failed%s"):format(id, at and (", first text difference at byte " .. at) or ""))
      for _, arm in ipairs({ "ref", "zig" }) do
        for _, f in ipairs(got[arm].failed) do print(("  %s: %s"):format(arm, f)) end
      end
      keep(case, "ref", got.ref.text)
      keep(case, "zig", got.zig.text)
    elseif agree and not known[id] then
      count.same = count.same + 1
      print("same     " .. id)
    elseif record_decision and not agree then
      known[id] = { id = id, decision = record_decision, ref = got.ref.text, zig = got.zig.text,
        ref_is_error = got.ref.is_error, zig_is_error = got.zig.is_error }
      recorded = recorded + 1
      count.known = count.known + 1
      print(("known    %s: recorded (%s)"):format(id, record_decision))
    elseif known[id] and got.ref.text == known[id].ref and got.zig.text == known[id].zig
      and got.ref.is_error == known[id].ref_is_error and got.zig.is_error == known[id].zig_is_error then
      count.known = count.known + 1
      print(("known    %s (%s)"):format(id, known[id].decision))
    elseif known[id] then
      count.differs = count.differs + 1
      bad = bad + 1
      print(("differs  %s: the output is not the known record (%s)"):format(id, known[id].decision))
      for _, arm in ipairs({ "ref", "zig" }) do
        local was = first_difference(known[id][arm], got[arm].text)
        if was then
          print(("  %s record: %q"):format(arm, window(known[id][arm], was)))
          print(("  %s now:    %q"):format(arm, window(got[arm].text, was)))
        elseif got[arm].is_error ~= known[id][arm .. "_is_error"] then
          print(("  %s is_error: record %s now %s"):format(arm, tostring(known[id][arm .. "_is_error"]),
            tostring(got[arm].is_error)))
        end
      end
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
assert(safe_root.check(real_base, nil))
assert(fs.remove_tree(real_base))
if recorded > 0 then
  local ids = {}
  for id in pairs(known) do ids[#ids + 1] = id end
  table.sort(ids)
  local out = {}
  for i, id in ipairs(ids) do out[i] = json.encode(known[id]) .. "\n" end
  assert(fs.write(known_file, table.concat(out)))
  print(("codemode_parity: %d known records written to %s"):format(recorded, known_file))
end
for _, set in ipairs(sets) do
  local c = counts[set]
  print(("codemode_parity %s: %d same, %d known, %d differ, %d not run%s"):format(set, c.same, c.known, c.differs,
    c.not_run, set:find("@", 1, true) and (", " .. c.void .. " void") or ""))
end
os.exit(bad == 0 and 0 or 1)
