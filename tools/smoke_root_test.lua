-- Negative only. Start in a new guard.XXXXXXXX folder under the worker's private scratch.
-- BIN runs the real scripts; those scripts receive no executable client or host to launch.
local bin, tools_dir = assert(arg[1]), assert(arg[2])
local base = fs.cwd()
assert(path.dir(base) == env.get("YMIR_SCRATCH") and path.base(base):match("^guard%.%w+$"))
assert(#assert(fs.list(base)) == 0, "test directory must start empty")
local candidate = path.join(base, "must-not-create-root")
local missing = path.join(candidate, "no-server")
local leaf = path.join(base, "child")
assert(fs.mkdir(leaf))
assert(fs.write(path.join(base, ".GIT"), "test marker\n"))

local function refuse(script, root_env, message, summary)
  local argv = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "YMIR_HEADLESS_REAL=1",
    "YMIR_SERVER=" .. missing, "YMIR_SCRATCH=" .. missing }
  if root_env then argv[#argv + 1] = root_env end
  for _, a in ipairs({ bin, "script", path.join(tools_dir, script) }) do argv[#argv + 1] = a end
  if script == "smoke.lua" then
    argv[#argv + 1] = missing
  else
    argv[#argv + 1] = path.join(base, ".GIT") -- Exists but cannot execute as a GUI.
    argv[#argv + 1] = "real_continue"
  end
  local r = proc.run(argv, { cwd = leaf, timeout = 10 })
  assert(r.exit == 1 and r.stdout:find(message .. "\n", 1, true), "missing refusal: " .. r.stdout)
  assert(r.stdout:find(summary, 1, true), "unexpected check count: " .. r.stdout)
  assert(not fs.exists(candidate), "refused path was created")
  print("ok   " .. script .. ": " .. message)
end

local smoke = "smoke: 0 passed, 1 failed, 0 skipped"
local headless = "headless: 0 passed, 1 failed, 0 skipped"
refuse("smoke.lua", "YMIR_SMOKE_ROOT=" .. candidate, "refuse YMIR_SMOKE_ROOT: " .. candidate, smoke)
refuse("headless_check.lua", "YMIR_HEADLESS_ROOT=" .. candidate,
  "refuse YMIR_HEADLESS_ROOT in real mode: " .. candidate .. "; unset it to use mktemp", headless)
-- No real root override masks the headless ancestor check. Smoke accepts the spelling, but must
-- reject the cwd before it even looks up that root. The nonexistent scratch is a second stop.
local ancestor = "refuse checkout ancestor: " .. base
refuse("headless_check.lua", nil, ancestor, headless)
refuse("smoke.lua", "YMIR_SMOKE_ROOT=/tmp/yh.GUARD000", ancestor, smoke)
print("root refusal: 4 passed")
