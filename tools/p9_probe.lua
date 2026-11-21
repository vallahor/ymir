-- The P9 probe driver: runs the Odin repository's tools/hostlink_probe.sh with the app on this repository's server.
--
--   ymir-server script tools/p9_probe.lua ODIN BUILD OUT [CASE...]
--
-- ODIN is the Odin repository (only read). BUILD is a folder with the app `ymir`, the server `ymir-server` under test
-- and the Odin `fake_provider`. OUT is a new folder: the probe root, the probe's output (OUT/probe.out) and the kept
-- case files (KEEP=1; their folder is named in probe.out). CASE: the probe's cases (default: all).
--
-- The probe root has a link to each top-level entry of ODIN, except two: `build` is a link to BUILD, and `tools` is a
-- folder of links in which the scripts that this driver changes are changed copies. Each change works around a
-- problem of the Odin scripts on this server (docs/metrics/p9.md); the driver prints them first. A change whose old
-- text is not found exactly once stops the driver: the Odin script changed and the change must be checked again.
-- Exit: 0 when every case passed, 1 when one failed, 2 on a usage or setup error.

local odin, build, out = arg[1], arg[2], arg[3]
if not (odin and build and out) then
  io.stderr:write("usage: ymir-server script tools/p9_probe.lua ODIN BUILD OUT [CASE...]\n")
  os.exit(2)
end
local function absolute(p)
  if p:sub(1, 1) == "/" then return p end
  return path.join(fs.cwd(), p)
end
odin, build, out = absolute(odin), absolute(build), absolute(out)

local function fail(why)
  io.stderr:write("p9_probe: " .. why .. "\n")
  os.exit(2)
end
for _, name in ipairs({ "ymir", "ymir-server", "fake_provider" }) do
  if not fs.exists(path.join(build, name)) then fail(path.join(build, name) .. " is missing") end
end
if not fs.exists(path.join(odin, "tools", "hostlink_probe.sh")) then fail(odin .. " has no tools/hostlink_probe.sh") end
if fs.exists(out) then fail(out .. " exists; give a new folder") end

-- The changes: file in tools/, the old text (found exactly once), the new text, and why.
local CHANGES = {
  {
    file = "headless_session.sh",
    why = "sidebar: the script sets user_version to the count of the SQL steps of SESSION_MIGRATIONS (3); the "
      .. "settings_out step has no SQL but is a version too, so the file it writes is version 4. The server refuses "
      .. "a session.db whose version is older than the one it knows. The change counts every step.",
    old = [=[VALUES (0, %s, %s);\n' "$n" "$QID"]=],
    new = [=[VALUES (0, %s, %s);\n' "$(sed -n 's/^SESSION_MIGRATIONS := \[?\]store\.Step{\(.*\)}$/\1/p' "$S" | grep -o '{[a-z]* = ' | wc -l | tr -d ' ')" "$QID"]=],
  },
  {
    file = "hostlink_probe.sh",
    why = "engine: the script calls pcall(require,'x') and expects false. On this server require is a plain "
      .. "unknown name (nil), and pcall of nil fails with a bad argument error. The change expects that error.",
    old = [=[grep -q 'FALLBACK-RESULT false' "$W/engine.req"]=],
    new = [=[grep -q "bad argument #1 to 'pcall' (function expected, got nil)" "$W/engine.req"]=],
  },
  {
    file = "hostlink_probe.sh",
    why = "codemode: the script starts its 24 bash calls with async.bash and takes them with await. That API is "
      .. "gone (P851); on this server async and await are plain unknown names. The change calls tools.bash directly "
      .. "and takes its result as it is.",
    old = [=[hs[i]=async.bash{command=late..'echo OUT-CMH-'..i} end for i=1,24 do own(await(hs[i]),i) end]=],
    new = [=[hs[i]=tools.bash{command=late..'echo OUT-CMH-'..i} end for i=1,24 do own(hs[i],i) end]=],
  },
}

local function count(text, old)
  local n, at = 0, 1
  while true do
    local i, j = text:find(old, at, true)
    if not i then return n end
    n, at = n + 1, j + 1
  end
end

local function run(argv, options)
  local r = proc.run(argv, options)
  if not r.ok then fail(table.concat(argv, " ") .. ": " .. tostring(r.error) .. " " .. (r.stderr or "")) end
  return r
end

local root = path.join(out, "root")
assert(fs.mkdir(path.join(root, "tools")))
for _, name in ipairs(assert(fs.list(odin))) do
  if name ~= "tools" and name ~= "build" then run({ "ln", "-s", path.join(odin, name), path.join(root, name) }) end
end
run({ "ln", "-s", build, path.join(root, "build") })

local changed = {}
for _, c in ipairs(CHANGES) do
  local text = changed[c.file] or assert(fs.read(path.join(odin, "tools", c.file)))
  local n = count(text, c.old)
  if n ~= 1 then fail(("%s: the old text is there %d times, not once (%s)"):format(c.file, n, c.old)) end
  local i, j = text:find(c.old, 1, true)
  changed[c.file] = text:sub(1, i - 1) .. c.new .. text:sub(j + 1)
  print(("change tools/%s: %s"):format(c.file, c.why))
end
for _, name in ipairs(assert(fs.list(path.join(odin, "tools")))) do
  local to = path.join(root, "tools", name)
  if changed[name] then assert(fs.write(to, changed[name])) else run({ "ln", "-s", path.join(odin, "tools", name), to }) end
end

-- The probe with a clean environment, as the Odin repository runs it.
local log = path.join(out, "probe.out")
local argv = { "env", "-i", "PATH=" .. (env.get("PATH") or "/usr/bin:/bin"), "HOME=" .. (env.get("HOME") or out),
  "USER=" .. (env.get("USER") or ""), "LOGNAME=" .. (env.get("LOGNAME") or ""), "TERM=xterm-256color",
  "SHELL=/bin/sh", "LANG=en_US.UTF-8", "KEEP=1", "sh", "-c", 'sh tools/hostlink_probe.sh "$@" >"$0" 2>&1', log }
for i = 4, #arg do argv[#argv + 1] = arg[i] end
local r = proc.run(argv, { cwd = root, timeout = 4 * 3600 })
local text = fs.read(log) or ""
for line in text:gmatch("[^\n]+") do
  if line:find("^ok ") or line:find("^FAIL ") or line:find("^kept ") or line:find(": .* failed$") or line:find(": rc=") then
    print(line)
  end
end
print(("probe exit %s, output %s"):format(tostring(r.exit), log))
os.exit(r.ok and 0 or 1)
