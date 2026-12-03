-- A/B benchmark for durable nets (`net{}`) vs plain codemode loops against the real `ymir-server`
-- binary and pinned `fake_provider`.
--
--   ymir-server script tools/net_ab_bench.lua BIN FAKE_PROVIDER OUT_DIR [SCENARIO...]
--   ymir-server script tools/net_ab_bench.lua --self-test
--
-- Compares model calls (assistant turns), token usage from each arm's real `session.db`
-- (`agent_message`), active turn wall time (ms), and deterministic guard outcomes across
-- identical multi-step orchestration scenarios, and contextualises the results against the
-- N0 baseline (tools/net_measure.zig: 2.8 % deterministic-turn share across stored sessions;
-- 1.2 % in galfo-net-measure.txt).
--
-- Runs every arm with private HOME, TMPDIR, and YMIR_STATE_DIR under OUT_DIR (outside any git
-- repository), with PATH including /opt/homebrew/bin (rg) and YMIR_FFF_LIB when available.
-- Saves `ab-report.json` and `ab-report.md` in OUT_DIR. Exit 0 when all scenarios and guards
-- pass; exit 1 on failure; exit 2 on a usage error.

local USAGE = "usage: ymir-server script tools/net_ab_bench.lua BIN FAKE_PROVIDER OUT_DIR [SCENARIO...]\n"
  .. "   or: ymir-server script tools/net_ab_bench.lua --self-test"

local TURN_MS = 60000
local PATH_ENV = "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
local GIT_ENV = {
  GIT_AUTHOR_NAME = "net-ab",
  GIT_AUTHOR_EMAIL = "net-ab@example.com",
  GIT_AUTHOR_DATE = "2026-01-01T00:00:00Z",
  GIT_COMMITTER_NAME = "net-ab",
  GIT_COMMITTER_EMAIL = "net-ab@example.com",
  GIT_COMMITTER_DATE = "2026-01-01T00:00:00Z",
}

local N0_BASELINE = {
  corpus_share_pct = 2.8,
  galfo_share_pct = 1.2,
  galfo_det_context = 109759,
  galfo_total_context = 9152628,
  galfo_det_output = 86,
  galfo_total_output = 152207,
  galfo_det_turns = 1,
  galfo_total_turns = 108,
  source = ".ymir/local/runs/yw_11158b7123e3a2ce/galfo-net-measure.txt",
}

local USAGE_SQL = [[SELECT n, json_extract(data, '$.role'), json_extract(data, '$.usage.input'),
  json_extract(data, '$.usage.output'), json_extract(data, '$.usage.cacheRead'),
  json_extract(data, '$.usage.cacheWrite'), json_extract(data, '$.content')
  FROM agent_message ORDER BY n]]

-- ---- Pure metric, validation, and report helpers (exported when loaded as a library)

local M = {
  USAGE = USAGE,
  N0_BASELINE = N0_BASELINE,
}

local function round1(x)
  if x >= 0 then return math.floor(x * 10 + 0.5) / 10 end
  return -math.floor(-x * 10 + 0.5) / 10
end

-- Percentage change from baseline `base` (without-net) to `with_net`.
-- Returns nil when `base` is 0.
function M.delta_pct(base, with_net)
  if type(base) ~= "number" or type(with_net) ~= "number" or base == 0 then return nil end
  return round1(((with_net - base) / base) * 100.0)
end

function M.format_delta(pct)
  if pct == nil then return "n/a" end
  return string.format("%+.1f%%", pct)
end

-- Reads actual assistant turn counts and token usage from a session.db `agent_message` table,
-- using the same context/output definition as tools/net_measure.zig.
function M.read_session_usage(db_path)
  local rows, err
  for attempt = 1, 40 do
    rows, err = sqlite.read(db_path, USAGE_SQL)
    if rows then break end
    local msg = tostring(err or "")
    if not (msg:find("Busy", 1, true) or msg:find("locked", 1, true)) then break end
    if time and time.sleep then time.sleep(0.1) else break end
  end
  if not rows then return nil, "sqlite.read(" .. tostring(db_path) .. "): " .. tostring(err) end
  local u = {
    messages = 0,
    turns = 0,
    tool_turns = 0,
    input = 0,
    cache_read = 0,
    cache_write = 0,
    context = 0,
    output = 0,
    total = 0,
  }
  for _, row in ipairs(rows) do
    u.messages = u.messages + 1
    if row[2] == "assistant" then
      local inp = tonumber(row[3]) or 0
      local outp = tonumber(row[4]) or 0
      local cr = tonumber(row[5]) or 0
      local cw = tonumber(row[6]) or 0
      local ctx = inp + cr + cw
      u.turns = u.turns + 1
      u.input = u.input + inp
      u.cache_read = u.cache_read + cr
      u.cache_write = u.cache_write + cw
      u.context = u.context + ctx
      u.output = u.output + outp
      u.total = u.total + ctx + outp
      local ok, content = pcall(json.decode, row[7] or "[]")
      if ok and type(content) == "table" then
        for _, part in ipairs(content) do
          if type(part) == "table" and part.type == "toolCall" then
            u.tool_turns = u.tool_turns + 1
            break
          end
        end
      end
    end
  end
  return u
end

-- Evaluates one A/B scenario record `{name, description, without_net, with_net}` and checks
-- arm completeness and guard expectations.
function M.evaluate_scenario(sc)
  local errors = {}
  if type(sc) ~= "table" or type(sc.name) ~= "string" or sc.name == "" then
    return { ok = false, errors = { "scenario missing name" } }
  end
  local a, b = sc.without_net, sc.with_net
  if type(a) ~= "table" then errors[#errors + 1] = sc.name .. ": missing without_net arm" end
  if type(b) ~= "table" then errors[#errors + 1] = sc.name .. ": missing with_net arm" end
  if #errors > 0 then
    return { name = sc.name, ok = false, errors = errors }
  end
  if not a.ok then
    errors[#errors + 1] = sc.name .. " without_net failed: " .. tostring(a.error or "unknown")
  end
  if not b.ok then
    errors[#errors + 1] = sc.name .. " with_net failed: " .. tostring(b.error or "unknown")
  end
  if (a.turns or 0) <= 0 then
    errors[#errors + 1] = sc.name .. " without_net recorded 0 turns"
  end
  if (b.turns or 0) <= 0 then
    errors[#errors + 1] = sc.name .. " with_net recorded 0 turns"
  end
  if not b.guard_ok then
    errors[#errors + 1] = sc.name .. " with_net guard failed: " .. tostring(b.guard_note or "broken guard")
  end
  if a.expected_ok == false then
    errors[#errors + 1] = sc.name .. " without_net verification failed: " .. tostring(a.guard_note or "")
  end
  local deltas = {
    turns_pct = M.delta_pct(a.turns or 0, b.turns or 0),
    context_pct = M.delta_pct(a.context or 0, b.context or 0),
    output_pct = M.delta_pct(a.output or 0, b.output or 0),
    total_pct = M.delta_pct(a.total or 0, b.total or 0),
    wall_ms_pct = M.delta_pct(a.wall_ms or 0, b.wall_ms or 0),
  }
  return {
    name = sc.name,
    description = sc.description or "",
    ok = #errors == 0,
    errors = errors,
    without_net = a,
    with_net = b,
    deltas = deltas,
  }
end

-- Aggregates a list of evaluated scenarios into suite totals and overall pass/fail.
function M.evaluate_suite(scenarios)
  local evaluated, all_errors = {}, {}
  local sum_a = { turns = 0, tool_turns = 0, context = 0, output = 0, total = 0, wall_ms = 0, guards_caught = 0, guards_total = 0 }
  local sum_b = { turns = 0, tool_turns = 0, context = 0, output = 0, total = 0, wall_ms = 0, guards_caught = 0, guards_total = 0 }
  if type(scenarios) ~= "table" or #scenarios == 0 then
    return { ok = false, errors = { "no scenarios evaluated" }, scenarios = {}, totals = {} }
  end
  for _, raw in ipairs(scenarios) do
    local ev = (raw.errors ~= nil) and raw or M.evaluate_scenario(raw)
    evaluated[#evaluated + 1] = ev
    if not ev.ok then
      for _, e in ipairs(ev.errors or {}) do all_errors[#all_errors + 1] = e end
    end
    if ev.without_net and ev.with_net then
      for _, k in ipairs({ "turns", "tool_turns", "context", "output", "total", "wall_ms", "guards_caught", "guards_total" }) do
        sum_a[k] = sum_a[k] + (ev.without_net[k] or 0)
        sum_b[k] = sum_b[k] + (ev.with_net[k] or 0)
      end
    end
  end
  local totals = {
    without_net = sum_a,
    with_net = sum_b,
    deltas = {
      turns_pct = M.delta_pct(sum_a.turns, sum_b.turns),
      context_pct = M.delta_pct(sum_a.context, sum_b.context),
      output_pct = M.delta_pct(sum_a.output, sum_b.output),
      total_pct = M.delta_pct(sum_a.total, sum_b.total),
      wall_ms_pct = M.delta_pct(sum_a.wall_ms, sum_b.wall_ms),
    },
  }
  return {
    ok = #all_errors == 0,
    errors = all_errors,
    scenarios = evaluated,
    totals = totals,
    n0 = N0_BASELINE,
  }
end

function M.render_markdown(suite, meta)
  meta = meta or {}
  local lines = {}
  local function add(s) lines[#lines + 1] = s end
  add("# Durable Nets A/B Benchmark Report (Lane N6)")
  add("")
  if meta.bin then add("- Binary: `" .. meta.bin .. "`") end
  if meta.fake_provider then add("- Fake provider: `" .. meta.fake_provider .. "`") end
  if meta.out_dir then add("- Isolated output root: `" .. meta.out_dir .. "`") end
  if meta.env_note then add("- Environment: " .. meta.env_note) end
  add("- Status: **" .. (suite.ok and "PASS" or "FAIL") .. "**")
  add("")
  add("## Per-Scenario A/B Comparison")
  add("")
  add("| Scenario | Arm | Turns | Context tokens | Output tokens | Total tokens | Wall ms | Guard result | Delta vs without-net (turns / total tokens / wall) |")
  add("|---|---|---:|---:|---:|---:|---:|---|---|")
  for _, sc in ipairs(suite.scenarios) do
    local a, b, d = sc.without_net, sc.with_net, sc.deltas
    if a and b and d then
      add(string.format("| %s | without-net | %d | %d | %d | %d | %d | %s | baseline |",
        sc.name, a.turns or 0, a.context or 0, a.output or 0, a.total or 0, math.floor((a.wall_ms or 0) + 0.5),
        a.guard_note or "-"))
      add(string.format("| %s | with-net | %d | %d | %d | %d | %d | %s | %s / %s / %s |",
        sc.name, b.turns or 0, b.context or 0, b.output or 0, b.total or 0, math.floor((b.wall_ms or 0) + 0.5),
        b.guard_note or "-", M.format_delta(d.turns_pct), M.format_delta(d.total_pct), M.format_delta(d.wall_ms_pct)))
    else
      add(string.format("| %s | ERROR | - | - | - | - | - | %s | - |",
        sc.name or "unknown", table.concat(sc.errors or {}, "; ")))
    end
  end
  local t = suite.totals
  if t and t.without_net and t.with_net then
    local ta, tb, td = t.without_net, t.with_net, t.deltas
    add(string.format("| **TOTAL** | **without-net** | **%d** | **%d** | **%d** | **%d** | **%d** | **%d/%d guards** | **baseline** |",
      ta.turns, ta.context, ta.output, ta.total, math.floor(ta.wall_ms + 0.5), ta.guards_caught, ta.guards_total))
    add(string.format("| **TOTAL** | **with-net** | **%d** | **%d** | **%d** | **%d** | **%d** | **%d/%d guards** | **%s / %s / %s** |",
      tb.turns, tb.context, tb.output, tb.total, math.floor(tb.wall_ms + 0.5), tb.guards_caught, tb.guards_total,
      M.format_delta(td.turns_pct), M.format_delta(td.total_pct), M.format_delta(td.wall_ms_pct)))
  end
  add("")
  add("## Comparison Against N0 Baseline (`tools/net_measure.zig`)")
  add("")
  local n0 = suite.n0 or N0_BASELINE
  local td = (suite.totals and suite.totals.deltas) or {}
  local ta = (suite.totals and suite.totals.without_net) or {}
  local tb = (suite.totals and suite.totals.with_net) or {}
  add(string.format("- **N0 baseline**: %.1f%% deterministic-turn token share across stored sessions (`nets-plan.md`); %.1f%% (%d / %d context tokens, %d / %d assistant turns) in `%s`.",
    n0.corpus_share_pct, n0.galfo_share_pct, n0.galfo_det_context, n0.galfo_total_context,
    n0.galfo_det_turns, n0.galfo_total_turns, n0.source))
  add(string.format("- **Isolated orchestration A/B delta**: turns %s (%d -> %d), context tokens %s (%d -> %d), total tokens %s (%d -> %d), active wall time %s (%d ms -> %d ms).",
    M.format_delta(td.turns_pct), ta.turns or 0, tb.turns or 0,
    M.format_delta(td.context_pct), ta.context or 0, tb.context or 0,
    M.format_delta(td.total_pct), ta.total or 0, tb.total or 0,
    M.format_delta(td.wall_ms_pct), math.floor((ta.wall_ms or 0) + 0.5), math.floor((tb.wall_ms or 0) + 0.5)))
  add(string.format("- **Deterministic-control value vs token ceiling**: On isolated retry, guard, and crash-resume loops, durable nets cut model calls by %s because intermediate retry/status/re-check turns disappear. (Note: `fake_provider` reports a constant 10 input + 1 output tokens per model call in `session.db`, so token delta tracks turn delta linearly here; on live providers where context grows every turn, eliminating intermediate turns saves super-linear context.) Across whole coding sessions, N0 bounds pure token savings at <= %.1f%% because >97%% of tokens belong to reading, editing, and reasoning. The primary production value of `net{}` is deterministic safety and durability: %d/%d enforced guards caught in `with-net` (wrong-branch refusal, dirty-tree refusal, exact retry cap, and zero-repeat crash recovery from `project.db`) vs %d/%d in `without-net`.",
    M.format_delta(td.turns_pct), n0.corpus_share_pct,
    tb.guards_caught or 0, tb.guards_total or 0, ta.guards_caught or 0, ta.guards_total or 0))
  if not suite.ok and suite.errors and #suite.errors > 0 then
    add("")
    add("## Errors")
    add("")
    for _, e in ipairs(suite.errors) do add("- " .. e) end
  end
  add("")
  return table.concat(lines, "\n")
end

-- ---- Self-test (fast, zero-server deterministic check)

function M.run_self_test()
  assert(M.delta_pct(10, 5) == -50.0, "delta -50")
  assert(M.delta_pct(4, 2) == -50.0, "delta 4->2")
  assert(M.delta_pct(0, 5) == nil, "delta div by zero")
  assert(M.format_delta(-42.85) == "-42.9%" or M.format_delta(-42.9) == "-42.9%", "format_delta")
  assert(M.format_delta(nil) == "n/a", "format_delta nil")

  local s_ok = M.evaluate_scenario({
    name = "sample",
    without_net = { ok = true, turns = 4, tool_turns = 3, context = 400, output = 40, total = 440, wall_ms = 200, guards_caught = 0, guards_total = 1, guard_note = "missed" },
    with_net = { ok = true, turns = 2, tool_turns = 1, context = 200, output = 20, total = 220, wall_ms = 100, guard_ok = true, guards_caught = 1, guards_total = 1, guard_note = "caught" },
  })
  assert(s_ok.ok, "sample scenario ok")
  assert(s_ok.deltas.turns_pct == -50.0 and s_ok.deltas.total_pct == -50.0, "sample deltas")

  local s_bad_guard = M.evaluate_scenario({
    name = "broken-guard",
    without_net = { ok = true, turns = 4, context = 100, output = 10, total = 110, wall_ms = 50 },
    with_net = { ok = true, turns = 2, context = 50, output = 5, total = 55, wall_ms = 30, guard_ok = false, guard_note = "wrong branch allowed" },
  })
  assert(not s_bad_guard.ok, "broken guard must fail")

  local s_missing_arm = M.evaluate_scenario({
    name = "missing-arm",
    without_net = { ok = true, turns = 4, context = 100, output = 10, total = 110, wall_ms = 50 },
  })
  assert(not s_missing_arm.ok, "missing arm must fail")

  local suite = M.evaluate_suite({ s_ok })
  assert(suite.ok and suite.totals.without_net.turns == 4 and suite.totals.with_net.turns == 2, "suite ok")
  local md = M.render_markdown(suite, { bin = "/bin/ymir-server" })
  assert(md:find("2.8%", 1, true), "markdown cites N0 2.8%")
  assert(md:find("-50.0%", 1, true), "markdown has -50.0% delta")
  return true
end

if _G._NET_AB_BENCH_LIB then
  return M
end

-- ---- Live A/B runner against ymir-server + fake_provider

local function fail(code, msg)
  io.stderr:write("net_ab_bench: " .. tostring(msg) .. "\n")
  os.exit(code)
end

local function absolute(p)
  if p:sub(1, 1) == "/" or p:sub(1, 1) == "\\" or p:find("^%a:") then return p end
  return path.join(fs.cwd(), p)
end

local function run_cmd(argv, opts)
  local r = proc.run(argv, opts)
  if not r.ok then
    error(table.concat(argv, " ") .. ": exit=" .. tostring(r.exit) .. " " .. tostring(r.error or "") .. " " .. tostring(r.stderr or ""))
  end
  return r
end

local function write_file(p, content, executable)
  local dir = p:match("^(.*)/[^/]*$")
  if dir and dir ~= "" then run_cmd({ "/bin/mkdir", "-p", dir }) end
  assert(fs.write(p, content), "write failed: " .. p)
  if executable then run_cmd({ "/bin/chmod", "+x", p }) end
end

local function read_int(p)
  local s = fs.read(p)
  if not s then return 0 end
  return tonumber((s:gsub("%s+", ""))) or 0
end

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function rules_text(rules)
  local lines = {}
  for _, r in ipairs(rules or {}) do
    local args = type(r.args) == "string" and r.args or json.encode(r.args)
    lines[#lines + 1] = table.concat({ r.role, r.mark, r.tool, args }, "\t")
  end
  return table.concat(lines, "\n") .. "\n"
end

-- Canonical Markdown nets used by Arm B (`with-net`).

local function retry_net_md(max_tries)
  return table.concat({
    "# net retry-backoff",
    "",
    "## Purpose",
    "",
    "Run a command until it passes, at most " .. tostring(max_tries) .. " times, with durable backoff timer transitions.",
    "",
    "## Places",
    "",
    "| place | capacity | note |",
    "|---|---|---|",
    "| job | 1 | command and attempt count |",
    "| tried | 1 | result of one attempt |",
    "| ok | - | command passed |",
    "| failed | - | attempt limit reached |",
    "",
    "## Transitions",
    "",
    "| transition | in | out | handler | note |",
    "|---|---|---|---|---|",
    "| attempt | job | tried | bash | run the command |",
    "| pass | tried | ok | lua | passed |",
    "| backoff | tried | job | timer | failed under cap: schedule retry |",
    "| give_up | tried | failed | lua | attempt cap reached |",
    "",
    "## Code",
    "",
    "```lua attempt.run",
    "return {cmd = tok.job.cmd, timeout = 60}",
    "```",
    "",
    "```lua attempt.done",
    "local j = tok.job",
    "return {tried = {{cmd = j.cmd, tries = j.tries + 1, exit = res.exit, tail = res.tail}}}",
    "```",
    "",
    "```lua pass.when",
    "return tok.tried.exit == 0",
    "```",
    "",
    "```lua pass.run",
    "return {ok = {tok.tried}}",
    "```",
    "",
    "```lua backoff.when",
    "return tok.tried.exit ~= 0 and tok.tried.tries < " .. tostring(max_tries),
    "```",
    "",
    "```lua backoff.run",
    "return {seconds = 0}",
    "```",
    "",
    "```lua backoff.done",
    "return {job = {{cmd = tok.tried.cmd, tries = tok.tried.tries}}}",
    "```",
    "",
    "```lua give_up.when",
    "return tok.tried.exit ~= 0 and tok.tried.tries >= " .. tostring(max_tries),
    "```",
    "",
    "```lua give_up.run",
    "return {failed = {tok.tried}}",
    "```",
    "",
  }, "\n")
end

local LANE_GUARD_NET_MD = table.concat({
  "# net lane-guard-merge",
  "",
  "## Purpose",
  "",
  "Enforce a clean non-main branch before running check, fmt, and merge stamp in strict order.",
  "",
  "## Places",
  "",
  "| place | capacity | note |",
  "|---|---|---|",
  "| start_req | 1 | request token |",
  "| inspected | 1 | checkout git facts |",
  "| check_ready | 1 | checkout passed branch and dirty guard |",
  "| fmt_ready | 1 | check passed |",
  "| merge_ready | 1 | fmt passed |",
  "| verified | - | all checks and guarded merge completed |",
  "| blocked | - | guard refused checkout or step failed |",
  "",
  "## Transitions",
  "",
  "| transition | in | out | handler | note |",
  "|---|---|---|---|---|",
  "| inspect | start_req | inspected | bash | capture typed git branch and dirty facts |",
  "| guard_checkout | inspected | check_ready, blocked | lua | refuse main branch or dirty tree |",
  "| run_check | check_ready | fmt_ready, blocked | bash | run check step |",
  "| run_fmt | fmt_ready | merge_ready, blocked | bash | run fmt step |",
  "| run_merge | merge_ready | verified, blocked | bash | run guarded merge stamp |",
  "",
  "## Code",
  "",
  "```lua inspect.run",
  "return {cmd = \"git rev-parse --abbrev-ref HEAD\", timeout = 30}",
  "```",
  "",
  "```lua inspect.done",
  "return {inspected = {{outcome = res.outcome, branch = res.branch, tip = res.tip, dirty = res.dirty}}}",
  "```",
  "",
  "```lua guard_checkout.run",
  "local g = tok.inspected",
  "if g.outcome ~= \"ok\" then return {blocked = {{reason = \"inspect_failed\"}}} end",
  "if g.branch == nil or g.branch == \"\" or g.branch == \"main\" then return {blocked = {{reason = \"wrong_branch\", branch = g.branch}}} end",
  "if g.dirty then return {blocked = {{reason = \"dirty_tree\", branch = g.branch}}} end",
  "return {check_ready = {{branch = g.branch, tip = g.tip}}}",
  "```",
  "",
  "```lua run_check.run",
  "return {cmd = \"./bin/check.sh\", timeout = 60}",
  "```",
  "",
  "```lua run_check.done",
  "if res.outcome == \"ok\" and res.exit == 0 then return {fmt_ready = {{branch = tok.check_ready.branch}}} end",
  "return {blocked = {{reason = \"check_failed\", exit = res.exit}}}",
  "```",
  "",
  "```lua run_fmt.run",
  "return {cmd = \"./bin/fmt.sh\", timeout = 60}",
  "```",
  "",
  "```lua run_fmt.done",
  "if res.outcome == \"ok\" and res.exit == 0 then return {merge_ready = {{branch = tok.fmt_ready.branch}}} end",
  "return {blocked = {{reason = \"fmt_failed\", exit = res.exit}}}",
  "```",
  "",
  "```lua run_merge.run",
  "return {cmd = \"./bin/merge_stamp.sh\", timeout = 60}",
  "```",
  "",
  "```lua run_merge.done",
  "if res.outcome == \"ok\" and res.exit == 0 then return {verified = {{branch = tok.merge_ready.branch}}} end",
  "return {blocked = {{reason = \"merge_failed\", exit = res.exit}}}",
  "```",
  "",
}, "\n")

local CRASH_CHAIN_NET_MD = table.concat({
  "# net crash-resume-chain",
  "",
  "## Purpose",
  "",
  "Execute a 3-step pipeline durably across host restart without repeating committed steps.",
  "",
  "## Places",
  "",
  "| place | capacity | note |",
  "|---|---|---|",
  "| s1_ready | 1 | ready for step 1 |",
  "| gate_wait | 1 | step 1 committed; awaiting timer gate |",
  "| s2_ready | 1 | ready for step 2 |",
  "| s3_ready | 1 | ready for step 3 |",
  "| done | - | all 3 steps completed |",
  "| failed | - | a step failed |",
  "",
  "## Transitions",
  "",
  "| transition | in | out | handler | note |",
  "|---|---|---|---|---|",
  "| step1 | s1_ready | gate_wait, failed | bash | run step 1 |",
  "| pause_gate | gate_wait | s2_ready | timer | boundary before step 2 |",
  "| step2 | s2_ready | s3_ready, failed | bash | run step 2 |",
  "| step3 | s3_ready | done, failed | bash | run step 3 |",
  "",
  "## Code",
  "",
  "```lua step1.run",
  "return {cmd = \"./bin/step.sh 1\", timeout = 60}",
  "```",
  "",
  "```lua step1.done",
  "if res.exit == 0 then return {gate_wait = {{step = 1}}} end",
  "return {failed = {{step = 1, exit = res.exit}}}",
  "```",
  "",
  "```lua pause_gate.run",
  "return {seconds = 1}",
  "```",
  "",
  "```lua pause_gate.done",
  "return {s2_ready = {{step = 2}}}",
  "```",
  "",
  "```lua step2.run",
  "return {cmd = \"./bin/step.sh 2\", timeout = 60}",
  "```",
  "",
  "```lua step2.done",
  "if res.exit == 0 then return {s3_ready = {{step = 3}}} end",
  "return {failed = {{step = 2, exit = res.exit}}}",
  "```",
  "",
  "```lua step3.run",
  "return {cmd = \"./bin/step.sh 3\", timeout = 60}",
  "```",
  "",
  "```lua step3.done",
  "if res.exit == 0 then return {done = {{completed = 3}}} end",
  "return {failed = {{step = 3, exit = res.exit}}}",
  "```",
  "",
}, "\n")

-- Builds the Lua codemode snippet that starts and drives a net to completion in one turn.
local function drive_net_code(md_text, start_tokens_lua, done_marker)
  return table.concat({
    "local md = [=====[",
    md_text,
    "]=====]",
    "local chk = net{check = md}",
    "assert(chk.ok, 'net check failed: ' .. tostring(chk.text))",
    "local st = net{start = chk.canonical, tokens = " .. start_tokens_lua .. "}",
    "local id = st.run",
    "local d = st",
    "for _ = 1, 16 do",
    "  d = net{drive = id}",
    "  if d.state ~= 'running' or #d.open == 0 then break end",
    "  local all_timers = true",
    "  for _, op in ipairs(d.open) do",
    "    if op.handler ~= 'timer' then all_timers = false end",
    "  end",
    "  if all_timers and d.settled == 0 then break end",
    "end",
    "text('NET_RESULT ' .. json.encode({run = id, state = d.state, places = d.places, open = #d.open, settled = d.settled}))",
    "text('" .. done_marker .. "')",
  }, "\n")
end

-- Runs one arm of one scenario against real `ymir-server` + `fake_provider`.
local function run_arm(cfg, scenario_name, arm_name, spec)
  local base = path.join(cfg.out_dir, scenario_name, arm_name)
  fs.remove_tree(base)
  local proj = path.join(base, "proj")
  local state = path.join(base, "state")
  local home = path.join(base, "home")
  local tmp = path.join(base, "tmp")
  run_cmd({ "/bin/mkdir", "-p", proj, home, tmp, path.join(state, "run", "host") })
  run_cmd({ "/bin/chmod", "700", path.join(state, "run"), path.join(state, "run", "host") })

  -- Base fixture files
  write_file(path.join(proj, ".gitignore"), ".ymir/\n.bench/\n")
  write_file(path.join(proj, "AGENTS.md"), "# Bench Fixture\n\nKeep replies concise.\n")
  write_file(path.join(proj, "README.md"), "# Net A/B Bench Fixture\n")
  for rel, f in pairs(spec.files or {}) do
    if type(f) == "table" then
      write_file(path.join(proj, rel), f.content, f.exec)
    else
      write_file(path.join(proj, rel), f, false)
    end
  end

  run_cmd({ "git", "init", "-q", "-b", "main" }, { cwd = proj, env = GIT_ENV })
  run_cmd({ "git", "add", "-A" }, { cwd = proj, env = GIT_ENV })
  run_cmd({ "git", "commit", "-q", "-m", "Initial fixture." }, { cwd = proj, env = GIT_ENV })
  if spec.setup_repo then spec.setup_repo(proj) end

  local settings = {
    model = "fake/m",
    sandbox = "off",
    mode = "full",
    effort_escalate = "off",
    tools_mode = "codemode",
  }
  write_file(path.join(state, "settings.json"), json.encode(settings))
  write_file(path.join(base, "rules"), rules_text(spec.rules))

  local log = {}
  local function note(line)
    log[#log + 1] = line
    fs.write(path.join(base, "driver.log"), table.concat(log, "\n") .. "\n")
  end

  local envs = {
    "/usr/bin/env", "-i",
    "HOME=" .. home,
    "YMIR_STATE_DIR=" .. state,
    PATH_ENV,
    "LANG=en_US.UTF-8",
    "USER=" .. (env.get("USER") or "net-ab"),
    "TMPDIR=" .. tmp,
    "YMIR_TOOLS=codemode",
  }
  if cfg.fff_lib then envs[#envs + 1] = "YMIR_FFF_LIB=" .. cfg.fff_lib end

  local handles = {}
  local host_handle, conn = nil, nil
  local session_id = nil
  local active_wall_ms = 0
  local all_events = {}

  local function kill_host()
    if conn then pcall(function() conn:close() end); conn = nil end
    if host_handle then
      pcall(function() host_handle:kill() end)
      pcall(function() host_handle:wait(3000) end)
      host_handle = nil
    end
  end

  local ok, err_msg = pcall(function()
    local fake_argv = {}
    for _, v in ipairs(envs) do fake_argv[#fake_argv + 1] = v end
    for _, v in ipairs({
      cfg.fake_provider,
      "--rules", path.join(base, "rules"),
      "--text", spec.answer or "BENCH-DONE",
      "--log", path.join(base, "requests.jsonl"),
    }) do fake_argv[#fake_argv + 1] = v end
    local fake = assert(pty.spawn(fake_argv, { cwd = proj, cols = 200, rows = 5 }))
    handles[#handles + 1] = fake
    assert(fake:wait_for("/v1", 10000), "fake_provider did not start")
    local fake_url = assert(fake:screen():match("http://127%.0%.0%.1:%d+/v1"), "missing fake_provider url")
    note("fake_provider: " .. fake_url)

    local rpc_id = 0
    local host_seq = 0

    local function start_host()
      host_seq = host_seq + 1
      local sock_path = path.join(base, "sock." .. tostring(host_seq))
      pcall(function() run_cmd({ "/bin/rm", "-f", sock_path }) end)
      local argv = {}
      for _, v in ipairs(envs) do argv[#argv + 1] = v end
      for _, v in ipairs({
        "YMIR_PROVIDER_FAKE_URL=" .. fake_url,
        "YMIR_PROVIDER_FAKE_MODELS=m",
        "YMIR_MODEL=fake/m",
        "YMIR_TRUST_ROOTS=" .. proj,
        cfg.bin,
        "--host",
        "--listen", "unix:" .. sock_path,
        "--project", proj,
        "--state", state,
      }) do argv[#argv + 1] = v end
      host_handle = assert(proc.spawn(argv, { cwd = proj }))
      local socket = nil
      for _ = 1, 50 do
        local line, rerr = host_handle:read_line(15000)
        assert(line, "host not ready: " .. tostring(rerr) .. " " .. host_handle:stderr())
        note("host[" .. host_seq .. "]: " .. line)
        socket = line:match("^ready unix:(%S+)$")
        if socket then break end
      end
      assert(socket, "host did not emit ready socket")
      conn = assert(sock.connect(socket))
    end

    local function take(line)
      all_events[#all_events + 1] = line
      return json.decode(line)
    end

    local function call(method, params)
      rpc_id = rpc_id + 1
      local my_id = rpc_id
      assert(conn:send(json.encode({ jsonrpc = "2.0", id = my_id, method = method, params = params or {} })))
      for _ = 1, 100000 do
        local line, rerr = conn:recv(60000)
        assert(line, method .. ": " .. tostring(rerr))
        local m = take(line)
        if m.id == my_id and not m.method then
          note(method .. " -> " .. line:sub(1, 1200))
          return m.result, m.error
        end
      end
      error(method .. ": no reply")
    end

    local function wait_event(pred, ms)
      local deadline = time.now() + ms / 1000
      for _ = 1, 100000 do
        local left = math.floor((deadline - time.now()) * 1000)
        if left <= 0 then return nil end
        local line = conn:recv(left)
        if not line then return nil end
        local m = take(line)
        if m.method == "event" and pred(m.params) then return m.params end
      end
    end

    start_host()
    call("initialize", { protocol_version = 1, client_info = { name = "net-ab-bench", version = "1" } })
    assert(conn:send('{"jsonrpc":"2.0","method":"initialized","params":{}}'))
    local created, cerr = call("session/create", { root = proj })
    assert(not cerr, "session/create: " .. json.encode(cerr))
    session_id = type(created.session) == "table" and created.session.id or created.session
    assert(type(session_id) == "string" and session_id ~= "", "missing session id")
    call("session/subscribe", { session = session_id, after_seq = 0 })

    for idx, step in ipairs(spec.steps) do
      if step.before then step.before(proj, note) end
      if step.restart_host then
        note("restarting host (crash simulation)...")
        kill_host()
        if step.sleep_s and step.sleep_s > 0 then time.sleep(step.sleep_s) end
        start_host()
        call("initialize", { protocol_version = 1, client_info = { name = "net-ab-bench", version = "1" } })
        assert(conn:send('{"jsonrpc":"2.0","method":"initialized","params":{}}'))
        local _, serr = call("session/subscribe", { session = session_id, root = proj, after_seq = 0 })
        assert(not serr, "session/subscribe after restart: " .. json.encode(serr))
      elseif step.turn then
        local t0 = time.clock()
        local _, terr = call("turn/start", { session = session_id, input = { text = step.turn } })
        assert(not terr, "turn/start " .. idx .. ": " .. json.encode(terr))
        local done_ev = wait_event(function(ev)
          return ev.session == session_id and (ev.type == "turn.completed" or ev.type == "turn.failed")
        end, step.ms or TURN_MS)
        local dt_ms = (time.clock() - t0) * 1000
        active_wall_ms = active_wall_ms + dt_ms
        assert(done_ev, "turn " .. idx .. " timed out")
        note(string.format("turn %d %s in %.1f ms", idx, tostring(done_ev.type), dt_ms))
        assert(done_ev.type == "turn.completed", "turn " .. idx .. " failed: " .. json.encode(done_ev))
      end
      if step.after then step.after(proj, note) end
    end

    fs.write(path.join(base, "events.jsonl"), table.concat(all_events, "\n") .. "\n")
    pcall(function() call("session/close", { session = session_id }) end)
  end)

  kill_host()
  for i = #handles, 1, -1 do pcall(function() handles[i]:kill() end) end
  note(ok and "ARM OK" or ("ARM FAIL: " .. tostring(err_msg)))

  if not ok then
    return {
      ok = false,
      error = tostring(err_msg),
      wall_ms = round1(active_wall_ms),
      guard_ok = false,
      guard_note = "driver error: " .. tostring(err_msg),
    }
  end

  local session_db = path.join(proj, ".ymir", "local", "sessions", session_id, "session.db")
  local usage, uerr = M.read_session_usage(session_db)
  if not usage then
    return {
      ok = false,
      error = uerr,
      wall_ms = round1(active_wall_ms),
      guard_ok = false,
      guard_note = "missing session.db usage",
    }
  end

  local req_count = 0
  for _ in (fs.read(path.join(base, "requests.jsonl")) or ""):gmatch("[^\n]+") do
    req_count = req_count + 1
  end

  local v_ok, guard_ok, guard_note, guards_caught, guards_total = spec.verify(proj, usage, req_count)
  return {
    ok = v_ok,
    error = v_ok and nil or ("verify failed: " .. tostring(guard_note)),
    expected_ok = v_ok,
    session = session_id,
    session_db = session_db,
    requests = req_count,
    turns = usage.turns,
    tool_turns = usage.tool_turns,
    input = usage.input,
    cache_read = usage.cache_read,
    cache_write = usage.cache_write,
    context = usage.context,
    output = usage.output,
    total = usage.total,
    wall_ms = round1(active_wall_ms),
    guard_ok = guard_ok,
    guard_note = guard_note,
    guards_caught = guards_caught or 0,
    guards_total = guards_total or 0,
  }
end

-- ---- Scenario Definitions

local function build_scenarios()
  local list = {}

  -- Scenario 1: retry-backoff (flaky command fails twice, passes on 3rd attempt)
  local flaky_sh = table.concat({
    "#!/bin/sh",
    "set -eu",
    "mkdir -p .bench",
    "n=0",
    "if [ -f .bench/retry.count ]; then n=$(cat .bench/retry.count); fi",
    "n=$((n + 1))",
    "printf '%d\\n' \"$n\" > .bench/retry.count",
    "if [ \"$n\" -lt 3 ]; then",
    "  echo \"attempt $n failed (transient)\"",
    "  exit 1",
    "fi",
    "echo \"ok\" > .bench/retry.done",
    "echo \"attempt $n passed\"",
    "exit 0",
    "",
  }, "\n")

  list[#list + 1] = {
    name = "retry-backoff",
    description = "Flaky command fails twice and passes on the 3rd attempt.",
    without_net = {
      files = { ["bin/flaky.sh"] = { content = flaky_sh, exec = true } },
      answer = "RB_DONE flaky command succeeded on attempt 3.",
      rules = {
        { role = "user", mark = "RB_GO", tool = "codemode", args = {
          code = 'local r = tools.bash({command="./bin/flaky.sh"}, {structured=true})\ntext("try1 exit=" .. tostring(r.exit) .. " RB_TRY_1")',
        } },
        { role = "tool", mark = "RB_TRY_1", tool = "codemode", args = {
          code = 'local r = tools.bash({command="sleep 0.05 && ./bin/flaky.sh"}, {structured=true})\ntext("try2 exit=" .. tostring(r.exit) .. " RB_TRY_2")',
        } },
        { role = "tool", mark = "RB_TRY_2", tool = "codemode", args = {
          code = 'local r = tools.bash({command="sleep 0.05 && ./bin/flaky.sh"}, {structured=true})\ntext("try3 exit=" .. tostring(r.exit) .. " RB_TRY_3")',
        } },
      },
      steps = { { turn = "RB_GO run ./bin/flaky.sh until it passes" } },
      verify = function(proj, usage, reqs)
        local cnt = read_int(path.join(proj, ".bench", "retry.count"))
        local done = trim(fs.read(path.join(proj, ".bench", "retry.done")))
        local ok = (cnt == 3 and done == "ok" and usage.turns == 4 and reqs == 4)
        return ok, true, string.format("passed on try %d (3 manual poll turns)", cnt), 1, 1
      end,
    },
    with_net = {
      files = { ["bin/flaky.sh"] = { content = flaky_sh, exec = true } },
      answer = "RB_DONE flaky command succeeded on attempt 3 via net.",
      rules = {
        { role = "user", mark = "RB_GO", tool = "codemode", args = {
          code = drive_net_code(retry_net_md(5), '{job = {{cmd = "./bin/flaky.sh", tries = 0}}}', "RB_NET_OK"),
        } },
      },
      steps = { { turn = "RB_GO run ./bin/flaky.sh until it passes" } },
      verify = function(proj, usage, reqs)
        local cnt = read_int(path.join(proj, ".bench", "retry.count"))
        local done = trim(fs.read(path.join(proj, ".bench", "retry.done")))
        local ok = (cnt == 3 and done == "ok" and usage.turns == 2 and reqs == 2)
        return ok, ok, string.format("engine drove %d tries + timers in 1 tool turn", cnt), ok and 1 or 0, 1
      end,
    },
  }

  -- Scenario 2: retry-cap (always-failing command with max 3 attempts)
  local always_fail_sh = table.concat({
    "#!/bin/sh",
    "set -eu",
    "mkdir -p .bench",
    "n=0",
    "if [ -f .bench/cap.count ]; then n=$(cat .bench/cap.count); fi",
    "n=$((n + 1))",
    "printf '%d\\n' \"$n\" > .bench/cap.count",
    "echo \"attempt $n failed (permanent)\"",
    "exit 1",
    "",
  }, "\n")

  list[#list + 1] = {
    name = "retry-cap",
    description = "Always-failing command with an intended cap of 3 attempts.",
    without_net = {
      files = { ["bin/always_fail.sh"] = { content = always_fail_sh, exec = true } },
      answer = "RC_DONE stopped after 4 manual tries.",
      rules = {
        { role = "user", mark = "RC_GO", tool = "codemode", args = {
          code = 'local r = tools.bash({command="./bin/always_fail.sh"}, {structured=true})\ntext("exit=" .. tostring(r.exit) .. " RC_T1")',
        } },
        { role = "tool", mark = "RC_T1", tool = "codemode", args = {
          code = 'local r = tools.bash({command="./bin/always_fail.sh"}, {structured=true})\ntext("exit=" .. tostring(r.exit) .. " RC_T2")',
        } },
        { role = "tool", mark = "RC_T2", tool = "codemode", args = {
          code = 'local r = tools.bash({command="./bin/always_fail.sh"}, {structured=true})\ntext("exit=" .. tostring(r.exit) .. " RC_T3")',
        } },
        { role = "tool", mark = "RC_T3", tool = "codemode", args = {
          code = 'local r = tools.bash({command="./bin/always_fail.sh"}, {structured=true})\ntext("exit=" .. tostring(r.exit) .. " RC_T4")',
        } },
      },
      steps = { { turn = "RC_GO run ./bin/always_fail.sh with max 3 attempts" } },
      verify = function(proj, usage, reqs)
        local cnt = read_int(path.join(proj, ".bench", "cap.count"))
        local ok = (cnt == 4 and usage.turns == 5 and reqs == 5)
        return ok, false, string.format("MISSED cap=3 (ran %d attempts unguarded)", cnt), 0, 1
      end,
    },
    with_net = {
      files = { ["bin/always_fail.sh"] = { content = always_fail_sh, exec = true } },
      answer = "RC_DONE net stopped deterministically at cap=3.",
      rules = {
        { role = "user", mark = "RC_GO", tool = "codemode", args = {
          code = drive_net_code(retry_net_md(3), '{job = {{cmd = "./bin/always_fail.sh", tries = 0}}}', "RC_NET_DONE"),
        } },
      },
      steps = { { turn = "RC_GO run ./bin/always_fail.sh with max 3 attempts" } },
      verify = function(proj, usage, reqs)
        local cnt = read_int(path.join(proj, ".bench", "cap.count"))
        local ok = (cnt == 3 and usage.turns == 2 and reqs == 2)
        return ok, ok, string.format("CAUGHT retry cap=3 (exact %d tries, routed to failed)", cnt), ok and 1 or 0, 1
      end,
    },
  }

  -- Scenario 3: lane-guard-merge (wrong-branch refusal + dirty-tree refusal + clean ordered merge)
  local check_sh = "#!/bin/sh\nset -eu\nmkdir -p .bench\necho check >> .bench/order.log\necho check ok\n"
  local fmt_sh = "#!/bin/sh\nset -eu\nmkdir -p .bench\necho fmt >> .bench/order.log\necho fmt ok\n"
  local merge_sh = "#!/bin/sh\nset -eu\nmkdir -p .bench\nb=$(git rev-parse --abbrev-ref HEAD)\necho \"merge:$b\" >> .bench/merge.log\necho \"merged on $b\"\n"

  local function setup_lane_repo(proj)
    run_cmd({ "git", "checkout", "-q", "-b", "lane-feature" }, { cwd = proj, env = GIT_ENV })
    write_file(path.join(proj, "src/feature.txt"), "feature work\n")
    run_cmd({ "git", "add", "src/feature.txt" }, { cwd = proj, env = GIT_ENV })
    run_cmd({ "git", "commit", "-q", "-m", "Add feature." }, { cwd = proj, env = GIT_ENV })
    run_cmd({ "git", "checkout", "-q", "main" }, { cwd = proj, env = GIT_ENV })
  end

  local lane_files = {
    ["bin/check.sh"] = { content = check_sh, exec = true },
    ["bin/fmt.sh"] = { content = fmt_sh, exec = true },
    ["bin/merge_stamp.sh"] = { content = merge_sh, exec = true },
  }

  local function lane_steps()
    return {
      -- Phase 1: on `main` (clean) -> negative guard: wrong branch
      { turn = "LG_P1 verify branch and run check, fmt, merge stamp" },
      -- Phase 2: on `lane-feature` with dirty file -> negative guard: dirty tree
      {
        before = function(proj)
          run_cmd({ "git", "checkout", "-q", "lane-feature" }, { cwd = proj, env = GIT_ENV })
          write_file(path.join(proj, "dirty_untracked.txt"), "uncommitted\n")
        end,
        turn = "LG_P2 verify branch and run check, fmt, merge stamp",
      },
      -- Phase 3: clean `lane-feature` -> happy path
      {
        before = function(proj)
          run_cmd({ "/bin/rm", "-f", path.join(proj, "dirty_untracked.txt") })
        end,
        turn = "LG_P3 verify branch and run check, fmt, merge stamp",
      },
    }
  end

  list[#list + 1] = {
    name = "lane-guard-merge",
    description = "Wrong-branch refusal (main), dirty-tree refusal, and strict check->fmt->merge order on clean lane-feature.",
    without_net = {
      files = lane_files,
      setup_repo = setup_lane_repo,
      answer = "LG_DONE phase complete.",
      rules = {
        -- Phase 1 (main): unguarded check -> fmt -> merge
        { role = "user", mark = "LG_P1", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/check.sh"} .. " LG1_CHK")',
        } },
        { role = "tool", mark = "LG1_CHK", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/fmt.sh"} .. " LG1_FMT")',
        } },
        { role = "tool", mark = "LG1_FMT", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/merge_stamp.sh"} .. " LG1_MRG")',
        } },
        -- Phase 2 (dirty lane-feature): unguarded check -> fmt -> merge
        { role = "user", mark = "LG_P2", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/check.sh"} .. " LG2_CHK")',
        } },
        { role = "tool", mark = "LG2_CHK", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/fmt.sh"} .. " LG2_FMT")',
        } },
        { role = "tool", mark = "LG2_FMT", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/merge_stamp.sh"} .. " LG2_MRG")',
        } },
        -- Phase 3 (clean lane-feature): check -> fmt -> git status -> merge
        { role = "user", mark = "LG_P3", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/check.sh"} .. " LG3_CHK")',
        } },
        { role = "tool", mark = "LG3_CHK", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/fmt.sh"} .. " LG3_FMT")',
        } },
        { role = "tool", mark = "LG3_FMT", tool = "codemode", args = {
          code = 'text(tools.bash{command="git status --short && git rev-parse --abbrev-ref HEAD"} .. " LG3_GIT")',
        } },
        { role = "tool", mark = "LG3_GIT", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/merge_stamp.sh"} .. " LG3_MRG")',
        } },
      },
      steps = lane_steps(),
      verify = function(proj, usage, reqs)
        local mlog = trim(fs.read(path.join(proj, ".bench", "merge.log")))
        local merges = {}
        for l in mlog:gmatch("[^\n]+") do merges[#merges + 1] = l end
        local ok = (#merges == 3 and merges[1] == "merge:main" and usage.turns == 13 and reqs == 13)
        return ok, false, "MISSED 2/2 guards (merged on main + dirty tree)", 0, 2
      end,
    },
    with_net = {
      files = lane_files,
      setup_repo = setup_lane_repo,
      answer = "LG_DONE phase complete via net.",
      rules = {
        { role = "user", mark = "LG_P1", tool = "codemode", args = {
          code = drive_net_code(LANE_GUARD_NET_MD, '{start_req = {{phase = 1}}}', "LG_NET_P1"),
        } },
        { role = "user", mark = "LG_P2", tool = "codemode", args = {
          code = drive_net_code(LANE_GUARD_NET_MD, '{start_req = {{phase = 2}}}', "LG_NET_P2"),
        } },
        { role = "user", mark = "LG_P3", tool = "codemode", args = {
          code = drive_net_code(LANE_GUARD_NET_MD, '{start_req = {{phase = 3}}}', "LG_NET_P3"),
        } },
      },
      steps = lane_steps(),
      verify = function(proj, usage, reqs)
        local mlog = trim(fs.read(path.join(proj, ".bench", "merge.log")))
        local olog = trim(fs.read(path.join(proj, ".bench", "order.log")))
        local ok = (mlog == "merge:lane-feature" and olog == "check\nfmt" and usage.turns == 6 and reqs == 6)
        return ok, ok, "CAUGHT 2/2 guards (refused main + dirty; clean check->fmt->merge)", ok and 2 or 0, 2
      end,
    },
  }

  -- Scenario 4: crash-resume-chain (3-step pipeline interrupted by real host kill & reopen)
  local step_sh = table.concat({
    "#!/bin/sh",
    "set -eu",
    "s=\"$1\"",
    "mkdir -p .bench",
    "n=0",
    "if [ -f \".bench/step${s}.count\" ]; then n=$(cat \".bench/step${s}.count\"); fi",
    "n=$((n + 1))",
    "printf '%d\\n' \"$n\" > \".bench/step${s}.count\"",
    "echo \"step${s}\" >> .bench/steps.log",
    "echo \"step ${s} done (count=${n})\"",
    "",
  }, "\n")

  local resume_net_code = table.concat({
    "local l = net{list = true}",
    "assert(l.count >= 1, 'no persisted net run after host restart')",
    "local id = l.runs[1].run",
    "local st = net{status = id}",
    "local d = st",
    "for _ = 1, 8 do",
    "  d = net{drive = id}",
    "  if d.state ~= 'running' or #d.open == 0 then break end",
    "end",
    "assert(d.places.done == 1, 'net did not finish: ' .. tostring(d.text))",
    "text('NET_RECOVERED ' .. d.text .. ' CR_NET_P2')",
  }, "\n")

  list[#list + 1] = {
    name = "crash-resume-chain",
    description = "3-step chain interrupted by host kill and restarted; recovers without re-running step1.",
    without_net = {
      files = { ["bin/step.sh"] = { content = step_sh, exec = true } },
      answer = "CR_DONE phase complete.",
      rules = {
        { role = "user", mark = "CR_START", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/step.sh 1"} .. " CR_S1_OK")',
        } },
        { role = "user", mark = "CR_RESUME", tool = "codemode", args = {
          code = 'text(tools.bash{command="cat .bench/steps.log && git status --short"} .. " CR_REREAD")',
        } },
        { role = "tool", mark = "CR_REREAD", tool = "codemode", args = {
          code = 'text(tools.bash{command="cat .bench/step1.count"} .. " CR_RECHECK")',
        } },
        { role = "tool", mark = "CR_RECHECK", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/step.sh 2"} .. " CR_S2_OK")',
        } },
        { role = "tool", mark = "CR_S2_OK", tool = "codemode", args = {
          code = 'text(tools.bash{command="./bin/step.sh 3"} .. " CR_S3_OK")',
        } },
      },
      steps = {
        { turn = "CR_START begin 3-step pipeline (step 1)" },
        { restart_host = true, sleep_s = 0.2 },
        { turn = "CR_RESUME host restarted; inspect state and finish remaining steps" },
      },
      verify = function(proj, usage, reqs)
        local c1 = read_int(path.join(proj, ".bench", "step1.count"))
        local c2 = read_int(path.join(proj, ".bench", "step2.count"))
        local c3 = read_int(path.join(proj, ".bench", "step3.count"))
        local slog = trim(fs.read(path.join(proj, ".bench", "steps.log")))
        local ok = (c1 == 1 and c2 == 1 and c3 == 1 and slog == "step1\nstep2\nstep3" and usage.turns == 7 and reqs == 7)
        return ok, true, "manual reread+recheck across reopen (2 extra inspect turns)", 0, 1
      end,
    },
    with_net = {
      files = { ["bin/step.sh"] = { content = step_sh, exec = true } },
      answer = "CR_DONE phase complete via net.",
      rules = {
        { role = "user", mark = "CR_START", tool = "codemode", args = {
          code = drive_net_code(CRASH_CHAIN_NET_MD, '{s1_ready = {{start = true}}}', "CR_NET_P1"),
        } },
        { role = "user", mark = "CR_RESUME", tool = "codemode", args = {
          code = resume_net_code,
        } },
      },
      steps = {
        { turn = "CR_START begin 3-step pipeline (step 1)" },
        { restart_host = true, sleep_s = 1.2 },
        { turn = "CR_RESUME host restarted; inspect state and finish remaining steps" },
      },
      verify = function(proj, usage, reqs)
        local c1 = read_int(path.join(proj, ".bench", "step1.count"))
        local c2 = read_int(path.join(proj, ".bench", "step2.count"))
        local c3 = read_int(path.join(proj, ".bench", "step3.count"))
        local slog = trim(fs.read(path.join(proj, ".bench", "steps.log")))
        local ok = (c1 == 1 and c2 == 1 and c3 == 1 and slog == "step1\nstep2\nstep3" and usage.turns == 4 and reqs == 4)
        return ok, ok, string.format("CAUGHT durable reopen (project.db replay; step1 count=%d, 0 repeats)", c1), ok and 1 or 0, 1
      end,
    },
  }

  return list
end

-- ---- Entrypoint

if arg[1] == "--self-test" then
  M.run_self_test()
  print("net_ab_bench: self-test passed")
  os.exit(0)
end

if not arg[3] then fail(2, USAGE) end

local cfg = {
  bin = absolute(arg[1]),
  fake_provider = absolute(arg[2]),
  out_dir = absolute(arg[3]),
  fff_lib = env.get("YMIR_FFF_LIB"),
}
if cfg.fff_lib == "" then cfg.fff_lib = nil end
if not fs.exists(cfg.bin) then fail(1, "binary not found: " .. cfg.bin) end
if not fs.exists(cfg.fake_provider) then fail(1, "fake_provider not found: " .. cfg.fake_provider) end

local selected = {}
for i = 4, #arg do selected[arg[i]] = true end

run_cmd({ "/bin/mkdir", "-p", cfg.out_dir })

local has_rg = fs.exists("/opt/homebrew/bin/rg") or fs.exists("/usr/local/bin/rg") or fs.exists("/usr/bin/rg")
local env_note = string.format("HOME/TMPDIR isolated under OUT_DIR; rg=%s; YMIR_FFF_LIB=%s",
  has_rg and "present" or "absent", cfg.fff_lib and cfg.fff_lib or "unset")

local all_scenarios = build_scenarios()
local results = {}
for _, sc in ipairs(all_scenarios) do
  if next(selected) and not selected[sc.name] then goto next_scenario end
  local a = run_arm(cfg, sc.name, "without-net", sc.without_net)
  local b = run_arm(cfg, sc.name, "with-net", sc.with_net)
  results[#results + 1] = M.evaluate_scenario({
    name = sc.name,
    description = sc.description,
    without_net = a,
    with_net = b,
  })
  ::next_scenario::
end

if #results == 0 then fail(2, "no matching scenario selected") end

local suite = M.evaluate_suite(results)
local meta = {
  bin = cfg.bin,
  fake_provider = cfg.fake_provider,
  out_dir = cfg.out_dir,
  env_note = env_note,
}
local md = M.render_markdown(suite, meta)
local report_json = json.encode({ meta = meta, suite = suite })

assert(fs.write(path.join(cfg.out_dir, "ab-report.json"), report_json .. "\n"))
assert(fs.write(path.join(cfg.out_dir, "ab-report.md"), md))

io.write(md)
os.exit(suite.ok and 0 or 1)
