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

-- workers, btw, oracle: the fake provider's rules call the agent tools `worker`, `consult` and `msg`. No server
-- offers them as agent tools now (the Odin server neither): the coordination calls are codemode helpers. Each rule
-- becomes a codemode call of the same helper.
local COORDINATION = "workers, btw, oracle: the fake provider's rules call the agent tools worker, consult and msg. "
  .. "No server offers them as agent tools (the Odin server neither); they are codemode calls: start and msg are "
  .. "helpers, consult is tools.consult. The change makes each rule a codemode call of the same action (a start with a "
  .. "scout_skip, which the Odin server needs), and the "
  .. "checks follow: the named btw worker, and the oracle's reply id (the Zig server keeps the host's request rows "
  .. "in the mail table, so the call is mail 3 there and mail 1 on the Odin server)."
for _, rule in ipairs({
  { [=[Q7START${TAB}worker${TAB}{"action":"start","task":"WTASKA: answer with one line"}]=],
    [=[Q7START${TAB}codemode${TAB}{"code":"text(start{name='wa',scout_skip='probe rule',task='WTASKA: answer with one line'})"}]=] },
  { [=[Q7RESUME${TAB}worker${TAB}{"action":"resume","id":"{{ID}}","text":"WRESUMEB: one more line"}]=],
    [=[Q7RESUME${TAB}codemode${TAB}{"code":"text(msg{to='{{ID}}',text='WRESUMEB: one more line'})"}]=] },
  { [=[Q7CONSULT${TAB}consult${TAB}{"question":"CQUESTIONC: is it fine?"}]=],
    [=[Q7CONSULT${TAB}codemode${TAB}{"code":"text(tools.consult{question='CQUESTIONC: is it fine?'})"}]=] },
  { [=[BTWSTART${TAB}worker${TAB}{"action":"start","task":"WBTWTASK: answer with one line"}]=],
    [=[BTWSTART${TAB}codemode${TAB}{"code":"text(start{name='wb',scout_skip='probe rule',task='WBTWTASK: answer with one line'})"}]=] },
  { [=[answer its workers${TAB}msg${TAB}{"action":"reply","id":1,"text":"ORANSWER blue"}]=],
    [=[answer its workers${TAB}codemode${TAB}{"code":"if not pcall(msg,{reply=3,text='ORANSWER blue'}) then msg{reply=1,text='ORANSWER blue'} end"}]=] },
  { [=[ORSTART${TAB}worker${TAB}{"action":"start","task":"WORTASK: ask main one question"}]=],
    [=[ORSTART${TAB}codemode${TAB}{"code":"local r=start{name='wo',scout_skip='probe rule',task='WORTASK: ask main one question'} text('Started '..r.run)"}]=] },
  { [=[WORTASK${TAB}msg${TAB}{"action":"call","to":"supervisor","text":"ORQUESTION: which color?"}]=],
    [=[WORTASK${TAB}codemode${TAB}{"code":"text(msg{call=true,to='supervisor',text='ORQUESTION: which color?'})"}]=] },
}) do
  CHANGES[#CHANGES + 1] = { file = "hostlink_probe.sh", why = COORDINATION, old = rule[1], new = rule[2] }
end
-- The checks that follow from the codemode rules above.
for _, check in ipairs({
  -- start{} without a step needs a name (the worker tool started an unnamed worker): the list shows that name.
  { [=[grep -q "\"Unnamed worker\"" "$W/btw.out"]=], [=[grep -q "\"wb\"" "$W/btw.out"]=] },
  -- The Zig server keeps the host's request rows (the start and its reply) in the mail table: the worker's call is
  -- mail 3 there, mail 1 on the Odin server. The oracle rule replies to 3, else to 1.
  { [=[FROM mail WHERE reply_to = 1 AND]=], [=[FROM mail WHERE reply_to IN (1, 3) AND]=] },
}) do
  CHANGES[#CHANGES + 1] = { file = "hostlink_probe.sh", why = COORDINATION, old = check[1], new = check[2] }
end
CHANGES[#CHANGES + 1] = {
  file = "hostlink_probe.sh",
  why = "parity: the script runs /ymir-run and waits for \"Continuation: Disabled\", then checks x-ymir/continuation "
    .. "on the wire. Continuations are out of the Zig server (C50, Odin 8d0b0f409), so the wait times out and stops "
    .. "the rest of the case. The change drops that step and its check; the other parity steps run as they are.",
  old = [=[echo == continuation
type "/ymir-run"
key enter
wait "Continuation: Disabled" 10000
]=],
  new = [=[echo == continuation
]=],
}
CHANGES[#CHANGES + 1] = {
  file = "hostlink_probe.sh",
  why = "parity: the check that goes with the dropped continuation step.",
  old = [=[	chk "continuation on the wire" 'grep -q "x-ymir/continuation" "$T"'
]=],
  new = "",
}
CHANGES[#CHANGES + 1] = {
  file = "hostlink_probe.sh",
  why = "parity: the check \"start settings in no file but the trace\" greps every file under the home, binaries "
    .. "too (grep -a). The host pins its runner binary in <project>/.ymir/local/bin/<build id>/, and that binary holds "
    .. "the text x-ymir/start, so the check finds it (the Odin baseline fails the same check). The change "
    .. "leaves the bin folders out of that grep.",
  old = [=[grep -rlaE "x-ymir/start|\"YMIR_SECURITY\":" "$H"]=],
  new = [=[grep -rlaE --exclude-dir=bin "x-ymir/start|\"YMIR_SECURITY\":" "$H"]=],
}
CHANGES[#CHANGES + 1] = {
  file = "hostlink_probe.sh",
  why = "workers: the check reads project.db with sqlite3 right after host_stop, which kills the host and its "
    .. "runners without a wait. sqlite3 has no busy timeout, so a lock of a runner that still ends gives no rows. The "
    .. "change gives that read a 5 s busy timeout.",
  old = [=[sqlite3 "$P/.ymir/local/project.db" "SELECT COUNT(*) FROM run WHERE supervisor <> ]=],
  new = [=[sqlite3 -cmd ".timeout 5000" "$P/.ymir/local/project.db" "SELECT COUNT(*) FROM run WHERE supervisor <> ]=],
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

local changed, printed = {}, {}
for _, c in ipairs(CHANGES) do
  local text = changed[c.file] or assert(fs.read(path.join(odin, "tools", c.file)))
  local n = count(text, c.old)
  if n ~= 1 then fail(("%s: the old text is there %d times, not once (%s)"):format(c.file, n, c.old)) end
  local i, j = text:find(c.old, 1, true)
  changed[c.file] = text:sub(1, i - 1) .. c.new .. text:sub(j + 1)
  if not printed[c.why] then print(("change tools/%s: %s"):format(c.file, c.why)) end
  printed[c.why] = true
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
