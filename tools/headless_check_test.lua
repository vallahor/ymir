-- Regressions of the headless check's command line (tools/headless_check.lua), run on the real
-- check with the real GUI:
--
--   ymir-server script tools/headless_check_test.lua GUI [--refusal-only]
--
-- GUI is the ymir binary (`zig build gui -Dgui`); ymir-server is next to it (or YMIR_SERVER).
-- Run it from the repo root. Prints `ok NAME` or `FAIL NAME: reason` per case and
-- `headless_check_test: P passed, F failed`. Exit 0 when no case failed, 1 when one failed,
-- 2 on a usage error.

local gui = arg[1]
if not gui then
  io.stderr:write("usage: ymir-server script tools/headless_check_test.lua GUI\n")
  os.exit(2)
end
local function absolute(p)
  if p:sub(1, 1) == "/" or p:find("^%a:") then return p end
  return path.join(fs.cwd(), p)
end
gui = absolute(gui)
local SERVER = absolute(env.get("YMIR_SERVER") or path.join(path.dir(gui), "ymir-server"))
local CHECK = absolute("tools/headless_check.lua")
local CHECK_TIMEOUT_S = 300
local SENTINEL = "a file of another owner: the check must leave it as it is\n"

local passed, failed = 0, 0
local function report(name, why)
  if why then
    failed = failed + 1
    print("FAIL " .. name .. ": " .. why)
  else
    passed = passed + 1
    print("ok   " .. name)
  end
end

-- The check on SCRIPT, with a fresh cwd and a small explicit environment.
local function check(script, vars)
  vars = vars or {}
  local root = assert(safe_root.new())
  local state = path.join(root, "state")
  assert(safe_root.check(root, nil, root, state))
  vars.YMIR_SERVER = vars.YMIR_SERVER or SERVER
  local argv = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "HOME=" .. root,
    "TMPDIR=" .. root, "YMIR_STATE_DIR=" .. state }
  for name, value in pairs(vars) do argv[#argv + 1] = name .. "=" .. value end
  for _, value in ipairs({ SERVER, "script", CHECK, gui, script }) do argv[#argv + 1] = value end
  local r = proc.run(argv, { cwd = root, timeout = CHECK_TIMEOUT_S })
  assert(fs.remove_tree(root))
  return r
end

-- True when a line of the text is exactly `line`.
local function has_line(text, line)
  for each in (text or ""):gmatch("[^\n]+") do
    if each == line then return true end
  end
  return false
end

-- (1) A root that exists is not the check's: the check fails and the root's files stay.
local function existing_root()
  local name = "an existing YMIR_HEADLESS_ROOT fails and keeps its files"
  local dir = assert(safe_root.new())
  assert(safe_root.check(dir, nil))
  local sentinel = path.join(dir, "sentinel")
  local ok, why = pcall(function()
    assert(fs.write(sentinel, SENTINEL))
    local r = check("fixture_sessions", { YMIR_HEADLESS_ROOT = dir })
    if r.ok then return "the check exited with 0" end
    if not has_line(r.stdout, "headless: 0 passed, 1 failed, 0 skipped") then
      return "no setup failure in the output:\n" .. tostring(r.stdout)
    end
    if fs.read(sentinel) ~= SENTINEL then return "the sentinel file changed or is gone" end
    return nil
  end)
  fs.remove_tree(dir)
  if not ok then return report(name, tostring(why)) end
  report(name, why)
end

-- (2) A script by name and by a suite path with `.` and `..` parts runs with its fixture.
local function suite_paths()
  local forms = {
    "fixture_sessions",
    path.join(fs.cwd(), "./ui/gui/testdata/headless/../headless/fixture_sessions.txt"),
  }
  for _, form in ipairs(forms) do
    local r = check(form)
    local why = nil
    if not r.ok then
      why = tostring(r.error) .. "\n" .. tostring(r.stdout)
    elseif not has_line(r.stdout, "ok   fixture_sessions") then
      why = "no `ok   fixture_sessions` line:\n" .. tostring(r.stdout)
    end
    report("fixture_sessions as " .. form, why)
  end
end

if not fs.exists(gui) then
  io.stderr:write("headless_check_test: no ymir at " .. gui .. "\n")
  os.exit(2)
end
-- Exercise the same entry point as `zig build headless`, not a copy of its path predicate.
-- A missing server path also makes an accidental successful host launch impossible.
local function refuse_real_override()
  local root = assert(safe_root.new())
  local candidate = path.join(root, "must-not-create-headless-root")
  assert(safe_root.check(root, nil, candidate))
  assert(not fs.exists(candidate), "test candidate already exists")
  local r = check("real_continue", { YMIR_HEADLESS_REAL = "1", YMIR_HEADLESS_ROOT = candidate,
    YMIR_SERVER = path.join(candidate, "no-server") })
  local refusal = "refuse YMIR_HEADLESS_ROOT in real mode: " .. candidate ..
    "; unset it to use a fresh root"
  assert(r.exit == 1 and r.stdout:find(refusal, 1, true), "missing root refusal: " .. r.stdout)
  assert(has_line(r.stdout, "headless: 0 passed, 1 failed, 0 skipped"))
  assert(not fs.exists(candidate), "refused path was created")
  assert(fs.remove_tree(root))
  print(refusal)
  report("real root override refused before setup", nil)
end

refuse_real_override()
if arg[2] ~= "--refusal-only" then
  existing_root()
  suite_paths()
end
print(("headless_check_test: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
