-- Negative only. Supply absolute BIN and TOOLS_DIR. No host or GUI executable is launched.
local bin, tools_dir = assert(arg[1]), assert(arg[2])
assert(bin:sub(1, 1) == "/" and tools_dir:sub(1, 1) == "/", "use absolute inputs")
local base = assert(safe_root.new())
local fixture = assert(safe_root.new())
local candidate = path.join(fixture, "must-not-create-root")
local missing = path.join(base, "no-server")
local marker = path.join(fixture, ".git")
local no_cwd_effects = path.join(base, ".ymir")
local sentinel = "foreign Git marker\n"

local function refuse(script, override, real, message, summary)
  assert(safe_root.check(base, nil, base, missing, no_cwd_effects))
  local argv = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "HOME=" .. base,
    "TMPDIR=" .. base, "YMIR_STATE_DIR=" .. no_cwd_effects, "YMIR_SERVER=" .. missing,
    "YMIR_SCRATCH=" .. fixture, override }
  if real then argv[#argv + 1] = "YMIR_HEADLESS_REAL=1" end
  for _, a in ipairs({ bin, "script", path.join(tools_dir, script) }) do argv[#argv + 1] = a end
  argv[#argv + 1] = script == "smoke.lua" and missing or marker
  if script == "headless_check.lua" then argv[#argv + 1] = "real_continue" end
  local r = proc.run(argv, { cwd = base, timeout = 10 })
  assert(r.exit == 1 and r.stdout:find(message, 1, true), "missing refusal: " .. r.stdout)
  assert(r.stdout:find(summary, 1, true), "unexpected check count: " .. r.stdout)
  assert(not fs.exists(candidate) and not fs.exists(no_cwd_effects), "created state on refusal")
  assert(fs.read(marker) == sentinel, "the foreign Git marker changed")
  print("ok   " .. script .. ": " .. message)
end

assert(safe_root.check(fixture, nil, marker))
assert(fs.write(marker, sentinel))
local ok, why = pcall(function()
  local smoke = "smoke: 0 passed, 1 failed, 0 skipped"
  local headless = "headless: 0 passed, 1 failed, 0 skipped"
  refuse("smoke.lua", "YMIR_SMOKE_ROOT=" .. candidate, false,
    "refuse YMIR_SMOKE_ROOT: " .. candidate, smoke)
  refuse("headless_check.lua", "YMIR_HEADLESS_ROOT=" .. candidate, true,
    "refuse YMIR_HEADLESS_ROOT in real mode: " .. candidate, headless)
  local diagnostic = "safe-root: " .. fixture .. ": the fixture project needs its own git init"
  refuse("headless_check.lua", "YMIR_HEADLESS_ROOT=" .. fixture, false, diagnostic, headless)
  refuse("smoke.lua", "YMIR_SMOKE_ROOT=" .. fixture, false, diagnostic, smoke)
end)
assert(fs.remove_tree(fixture))
assert(fs.remove_tree(base))
assert(ok, why)
print("root refusal: 4 passed")
