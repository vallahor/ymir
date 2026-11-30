-- Checks tools/net_measure.lua on a small session.db built here (no real data):
--
--   ymir-server script tools/net_measure_test.lua BIN TOOLS_DIR
--
-- Supply absolute BIN and TOOLS_DIR. The fixture needs /usr/bin/sqlite3 to write the database.
-- The expected numbers are computed by hand from the fixture below (see each message's comment).
local bin, tools_dir = assert(arg[1]), assert(arg[2])
assert(bin:sub(1, 1) == "/" and tools_dir:sub(1, 1) == "/", "use absolute inputs")
local root = assert(safe_root.new())
local script = path.join(tools_dir, "net_measure.lua")

local rows = {}
local function user(n, text)
  rows[#rows + 1] = { n, { role = "user", content = text } }
end
local function codemode(n, code, input, output, cache_read, cache_write)
  rows[#rows + 1] = { n, { role = "assistant", content = {
    { type = "toolCall", id = "c" .. n, name = "codemode", arguments = { code = code } } },
    usage = { input = input, output = output, cacheRead = cache_read or 0,
      cacheWrite = cache_write or 0 } } }
end
local function result(n, text, is_error)
  rows[#rows + 1] = { n, { role = "toolResult", content = { { type = "text", text = text } },
    isError = is_error or false } }
end

user(1, "go")
codemode(2, 'text(tools.read{path="a.zig"})', 10, 1) -- no rule, first time: no
result(3, "const a = 1;")
codemode(4, 'local j=tools.bash({command="zig build test",background=true},{structured=true}).job',
  20, 2, 5) -- a build is not deterministic: no
result(5, "job b1")
codemode(6, "local r=tools.bash({job=j,wait=120},{structured=true})\ntext(r.tail)", 30, 3, 0,
  10) -- wait (job=): context 40
result(7, "EXIT 0")
codemode(8, 'text(tail{path="run.log",n=30})', 50, 4) -- log: context 50
result(9, "All 12 passed")
rows[#rows + 1] = { 10, { role = "assistant", content = { { type = "toolCall", id = "c10",
  name = "bash", arguments = { command = "git merge --ff-only lane && git log --oneline -1" } } },
  usage = { input = 60, output = 5, cacheRead = 0, cacheWrite = 0 } } } -- merge after green: 60
result(11, "Fast-forward")
user(12, "next") -- ends the sequence 6, 8, 10
codemode(13, 'text(tools.read{path="a.zig"})', 70, 6) -- the line of message 2 again: repeat
result(14, "const a = 1;")
codemode(15, 'text(query{from="runs"})\ntools.edit{path="a.zig",oldText="a",newText="b"}',
  80, 7) -- an edit line has no rule: no
result(16, "summary: 1 failed")
codemode(17, 'text(tools.bash{command="git merge --ff-only x"})', 90, 8) -- merge after red: no
result(18, "error: not a fast-forward", true)
codemode(19, 'text(worker{id="w1"})\nwait{ids={"w1"}}', 100, 9) -- status and wait: wait
result(20, "w1 done")
rows[#rows + 1] = { 21, { role = "assistant", content = { { type = "text", text = "Done." } },
  usage = { input = 110, output = 10, cacheRead = 0, cacheWrite = 0 } } } -- no tool call: no
user(22, "more")
codemode(23, 'local s=[=[one]=]\ntools.write{path="t.lua",content=s}', 5, 1) -- new write: no
result(24, "ok")
codemode(25, 'local s=[=[two]=]\ntools.write{path="t.lua",content=s}', 5, 1) -- new input: no
result(26, "ok")
codemode(27, 'tools.edit{path="a.zig",edits={\n{oldText=[=[a]=],newText=[=[b]=]}}}', 5, 1) -- no
result(28, "ok")
codemode(29, 'tools.edit{path="a.zig",edits={\n{oldText=[=[c]=],newText=[=[d]=]}}}', 5,
  1) -- the same first line, another edit: no
result(30, "ok")
codemode(31, 'text(tools.bash{command="git status --short; git diff --stat"})', 5, 1) -- status
result(32, "M a.zig")

local sql = { "CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);" }
for _, r in ipairs(rows) do
  sql[#sql + 1] = string.format("INSERT INTO agent_message VALUES(%d, %d, '%s');", r[1], r[1],
    (json.encode(r[2]):gsub("'", "''")))
end
local db = path.join(root, "session.db")

local function lines(text)
  local out = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = (line:gsub("%s+", " ")) end
  return table.concat(out, "\n")
end
local function has(out, want)
  assert(out:find(want, 1, true), "missing: " .. want .. "\n--- output:\n" .. out)
end

local ok, why = pcall(function()
  local made = proc.run({ "/usr/bin/sqlite3", db },
    { stdin = table.concat(sql, "\n"), timeout = 30 })
  assert(made.exit == 0, "sqlite3: " .. tostring(made.stderr))

  local r = proc.run({ bin, "script", script, db }, { timeout = 60 })
  assert(r.exit == 0, "exit " .. tostring(r.exit) .. ": " .. tostring(r.stderr))
  local out = lines(r.stdout)
  has(out, " merge a bash part 'git merge --ff-only' when")
  has(out, " wait wait{, wait_for{ or job=")
  print("ok   the rules print")
  -- context: 10+25+40+50+60+70+80+90+100+110 + 5*5 = 660; output: 1+2+...+10 + 5 = 60
  has(out, " messages 32, assistant turns 15 (14 with tool calls), context tokens 660," ..
    " output tokens 60")
  print("ok   the session totals")
  has(out, "\n merge 1 60 9.1% 5 8.3%\n") -- 10; not 17 (red result)
  has(out, "\n wait 2 140 21.2% 12 20.0%\n") -- 6 and 19
  has(out, "\n log 1 50 7.6% 4 6.7%\n") -- 8
  has(out, "\n status 1 5 0.8% 1 1.7%\n") -- 31; 19 takes wait first
  has(out, "\n repeat 1 70 10.6% 6 10.0%\n") -- 13; not 25 and 29
  has(out, "\n all 6 325 49.2% 28 46.7%\n") -- not 2, 4, 15, 17, 21, 23, 25, 27, 29
  print("ok   the categories, with the negative cases left out")
  has(out, " sequences 4; top 4 by context")
  has(out, " 1. context 150 (22.7%), output 12, turns 3: 6 wait, 8 log, 10 merge\n")
  has(out, " 2. context 100 (15.2%), output 9, turns 1: 19 wait\n")
  has(out, " 3. context 70 (10.6%), output 6, turns 1: 13 repeat\n")
  has(out, " 4. context 5 (0.8%), output 1, turns 1: 31 status")
  print("ok   the sequences end at a user message and sort by context")

  local two = proc.run({ bin, "script", script, db, db }, { timeout = 60 })
  assert(two.exit == 0, "exit " .. tostring(two.exit) .. ": " .. tostring(two.stderr))
  out = lines(two.stdout)
  has(out, "all 2 files: messages 64, assistant turns 30, context tokens 1320, output tokens 120")
  has(out, "\n all 12 650 49.2% 56 46.7%")
  print("ok   two files add up")

  local none = proc.run({ bin, "script", script }, { timeout = 60 })
  assert(none.exit == 2 and none.stderr:find("usage: ymir-server script tools/net_measure.lua",
    1, true), "usage: " .. tostring(none.exit) .. " " .. tostring(none.stderr))
  local missing = proc.run({ bin, "script", script, path.join(root, "no.db") }, { timeout = 60 })
  assert(missing.exit == 1 and missing.stderr:find("net_measure: ", 1, true),
    "missing: " .. tostring(missing.exit) .. " " .. tostring(missing.stderr))
  print("ok   no argument gives the usage; a missing file fails")
end)
assert(fs.remove_tree(root))
assert(ok, why)
print("net_measure: 6 passed")
