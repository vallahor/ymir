-- Fast deterministic self-test for tools/net_ab_bench.lua:
--   ymir-server script tools/net_ab_bench_test.lua
--
-- Verifies metric aggregation from a synthetic SQLite session.db, percentage delta math,
-- suite aggregation, Markdown report rendering (including N0 2.8% comparison), and negative
-- cases (broken guard detection, missing arm detection, CLI usage errors).

local function find_bench_script()
  local self_path = arg[0] or "tools/net_ab_bench_test.lua"
  local dir = self_path:match("^(.*)/[^/]*$")
  if dir and dir ~= "" then
    local candidate = path.join(dir, "net_ab_bench.lua")
    if fs.exists(candidate) then return candidate end
  end
  return path.join(fs.cwd(), "tools", "net_ab_bench.lua")
end

local bench_path = find_bench_script()
local src = assert(fs.read(bench_path), "cannot read " .. bench_path)

_G._NET_AB_BENCH_LIB = true
local chunk, lerr = load(src, "@" .. bench_path)
assert(chunk, "failed to load net_ab_bench.lua: " .. tostring(lerr))
local M = assert(chunk(), "net_ab_bench.lua did not return module table")
_G._NET_AB_BENCH_LIB = nil

-- 1. Built-in self-test
assert(M.run_self_test(), "run_self_test failed")
print("ok   built-in delta and evaluator self-test")

-- 2. Synthetic session.db metric aggregation (exact hand-computed totals)
local root = assert(safe_root.new())
local ok, why = pcall(function()
  local function build_db(name, messages)
    local db = path.join(root, name)
    local sql = { "CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);" }
    for i, msg in ipairs(messages) do
      sql[#sql + 1] = string.format("INSERT INTO agent_message VALUES(%d, %d, '%s');",
        i, i * 1000, (json.encode(msg):gsub("'", "''")))
    end
    local r = proc.run({ "/usr/bin/sqlite3", db }, { stdin = table.concat(sql, "\n"), timeout = 30 })
    assert(r.exit == 0, "sqlite3 failed: " .. tostring(r.stderr))
    return db
  end

  local db_a = build_db("arm_a.db", {
    { role = "user", content = "run task" },
    { role = "assistant", content = { { type = "toolCall", id = "c1", name = "codemode", arguments = { code = "a" } } },
      usage = { input = 100, output = 20, cacheRead = 50, cacheWrite = 10 } },
    { role = "toolResult", content = { { type = "text", text = "fail 1" } } },
    { role = "assistant", content = { { type = "toolCall", id = "c2", name = "codemode", arguments = { code = "b" } } },
      usage = { input = 120, output = 25, cacheRead = 80, cacheWrite = 0 } },
    { role = "toolResult", content = { { type = "text", text = "ok" } } },
    { role = "assistant", content = { { type = "text", text = "done" } },
      usage = { input = 140, output = 15, cacheRead = 100, cacheWrite = 0 } },
  })
  -- Hand-computed Arm A:
  -- turns = 3 (tool_turns = 2)
  -- context = (100+50+10) + (120+80+0) + (140+100+0) = 160 + 200 + 240 = 600
  -- output  = 20 + 25 + 15 = 60
  -- total   = 660
  local ua = assert(M.read_session_usage(db_a))
  assert(ua.messages == 6, "ua.messages")
  assert(ua.turns == 3 and ua.tool_turns == 2, "ua turns")
  assert(ua.context == 600, "ua.context=" .. tostring(ua.context))
  assert(ua.output == 60, "ua.output=" .. tostring(ua.output))
  assert(ua.total == 660, "ua.total=" .. tostring(ua.total))

  local db_b = build_db("arm_b.db", {
    { role = "user", content = "run task" },
    { role = "assistant", content = { { type = "toolCall", id = "c1", name = "codemode", arguments = { code = "net{}" } } },
      usage = { input = 110, output = 30, cacheRead = 40, cacheWrite = 0 } },
    { role = "toolResult", content = { { type = "text", text = "net ok" } } },
    { role = "assistant", content = { { type = "text", text = "done" } },
      usage = { input = 120, output = 12, cacheRead = 60, cacheWrite = 0 } },
  })
  -- Hand-computed Arm B:
  -- turns = 2 (tool_turns = 1)
  -- context = (110+40+0) + (120+60+0) = 150 + 180 = 330
  -- output  = 30 + 12 = 42
  -- total   = 372
  local ub = assert(M.read_session_usage(db_b))
  assert(ub.turns == 2 and ub.tool_turns == 1, "ub turns")
  assert(ub.context == 330 and ub.output == 42 and ub.total == 372, "ub tokens")
  print("ok   session.db metric aggregation matches hand-computed totals")

  -- 3. Delta math + suite aggregation + Markdown report
  ua.ok, ua.wall_ms, ua.guards_caught, ua.guards_total, ua.guard_note = true, 400, 0, 2, "missed 2/2"
  ub.ok, ub.wall_ms, ub.guard_ok, ub.guards_caught, ub.guards_total, ub.guard_note = true, 250, true, 2, 2, "caught 2/2"
  local ev = M.evaluate_scenario({ name = "synth", without_net = ua, with_net = ub })
  assert(ev.ok, "ev ok")
  -- turns: (2-3)/3 = -33.3%; context: (330-600)/600 = -45.0%; total: (372-660)/660 = -43.6%; wall: (250-400)/400 = -37.5%
  assert(ev.deltas.turns_pct == -33.3, "turns_pct=" .. tostring(ev.deltas.turns_pct))
  assert(ev.deltas.context_pct == -45.0, "context_pct=" .. tostring(ev.deltas.context_pct))
  assert(ev.deltas.total_pct == -43.6, "total_pct=" .. tostring(ev.deltas.total_pct))
  assert(ev.deltas.wall_ms_pct == -37.5, "wall_ms_pct=" .. tostring(ev.deltas.wall_ms_pct))

  local suite = M.evaluate_suite({ ev })
  assert(suite.ok, "suite ok")
  local md = M.render_markdown(suite, { bin = "/abs/ymir-server", fake_provider = "/abs/fake_provider" })
  assert(md:find("| synth | without-net | 3 | 600 | 60 | 660 | 400 |", 1, true), "md arm A row")
  assert(md:find("| synth | with-net | 2 | 330 | 42 | 372 | 250 |", 1, true), "md arm B row")
  assert(md:find("-33.3% / -43.6% / -37.5%", 1, true), "md delta cell")
  assert(md:find("2.8%", 1, true) and md:find("1.2%", 1, true), "md N0 comparison")
  print("ok   delta math, suite totals, and Markdown report")

  -- 4. Negative cases: broken guard, missing arm, missing db, empty suite
  local broken = M.evaluate_scenario({
    name = "bad-guard",
    without_net = ua,
    with_net = { ok = true, turns = 2, context = 330, output = 42, total = 372, wall_ms = 250, guard_ok = false, guard_note = "dirty tree allowed" },
  })
  assert(not broken.ok and #broken.errors == 1 and broken.errors[1]:find("guard failed", 1, true), "broken guard rejected")

  local missing_arm = M.evaluate_scenario({ name = "no-net-arm", without_net = ua })
  assert(not missing_arm.ok and missing_arm.errors[1]:find("missing with_net arm", 1, true), "missing arm rejected")

  local bad_suite = M.evaluate_suite({ ev, broken, missing_arm })
  assert(not bad_suite.ok and #bad_suite.errors == 2, "suite propagates failures")

  local zero_suite = M.evaluate_suite({})
  assert(not zero_suite.ok, "empty suite fails")

  local bad_db, db_err = M.read_session_usage(path.join(root, "does-not-exist.db"))
  assert(bad_db == nil and db_err ~= nil, "missing db fails cleanly")
  print("ok   negative cases (broken guard, missing arm, empty suite, missing db)")

  -- 5. CLI checks against compiled ymir-server if present
  local bin = path.join(fs.cwd(), "zig-out", "bin", "ymir-server")
  if fs.exists(bin) then
    local st = proc.run({ bin, "script", bench_path, "--self-test" }, { timeout = 30 })
    assert(st.exit == 0 and st.stdout:find("self-test passed", 1, true), "cli --self-test failed: " .. tostring(st.stderr))
    local usage_r = proc.run({ bin, "script", bench_path }, { timeout = 30 })
    assert(usage_r.exit == 2 and usage_r.stderr:find("usage:", 1, true), "cli usage exit=" .. tostring(usage_r.exit))
    print("ok   CLI --self-test and usage error exit code 2")
  end
end)
assert(fs.remove_tree(root))
assert(ok, why)
print("net_ab_bench_test: all passed")
