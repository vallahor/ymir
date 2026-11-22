-- State conformance between two server binaries (docs: 13-state-layout section 4).
--
--   ymir-server script tools/state_conformance.lua --writer BIN --reader BIN
--
-- 1. The writer makes a state folder (a private root under the temp folder, one project, one session
--    with one durable event). The reader opens the project and session files with its runner,
--    reads the session and closes. The files keep their contents (WAL checkpoints aside).
-- 2. The same with the roles swapped.
-- 3. After the same workload on both binaries, project.db and session.db have the same
--    user_version and the same sqlite_schema rows.
-- 4. As 1, and the writer then runs a `!!` line: when it runs it as a bypass line, session.db has
--    the `user_bypass` table with the 13a text and one row; the reader still opens the files and
--    does not change them.
-- 5. The same with the roles swapped.
--
-- The worker run, plan and lesson parts join in P7, the consent rows in P8.
-- Each run gets a private HOME (and USERPROFILE) and YMIR_STATE_DIR under its root, never ~/.ymir.
-- The runner gets its requests on stdin (proc.run's stdin option); the database reads go through
-- the script library's sqlite.read. No shell and no sqlite3 program: it runs on macOS, Linux
-- and Windows.
-- Exit 0 when every check passes, 1 when one fails, 2 on a usage error.

local usage = "usage: ymir-server script tools/state_conformance.lua --writer BIN --reader BIN\n"
local bins = {}
local i = 1
while i <= #arg do
  local name, value = arg[i], arg[i + 1]
  if (name == "--writer" or name == "--reader") and value then
    bins[name:sub(3)] = value
  else
    io.stderr:write(usage)
    os.exit(2)
  end
  i = i + 2
end
if not bins.writer or not bins.reader then
  io.stderr:write(usage)
  os.exit(2)
end
for role, bin in pairs(bins) do
  if not (bin:sub(1, 1) == "/" or bin:find("^%a:")) then bins[role] = path.join(fs.cwd(), bin) end
end

local SESSION = "s_conformance"
local TITLE = "conformance"
local RUN_SECONDS = 60
local failures = 0

local function fail(check, text)
  failures = failures + 1
  print(("FAIL check %s: %s"):format(check, text))
end

-- The temp folder: TEMP or TMP on Windows, else /tmp.
local TEMP = env.get("TEMP") or env.get("TMP") or "/tmp"

-- A fresh private root: HOME, the state root and the project.
local function new_root(label)
  local root = path.join(TEMP, ("ymir-state-conformance-%s-%d"):format(label, math.floor(time.now() * 1000)))
  for _, sub in ipairs({ "home", "state", "proj" }) do
    local ok, err = fs.mkdir(path.join(root, sub))
    if not ok and err then error(err) end
  end
  return root
end

-- Runs a binary's runner on the root's project with these request lines; returns its stdout.
local function run_runner(bin, root, requests, log)
  local proj, home = path.join(root, "proj"), path.join(root, "home")
  local r = proc.run({ bin, "--run", "--root", proj, "--session", SESSION }, {
    cwd = proj,
    stdin = table.concat(requests, "\n") .. "\n",
    env = { HOME = home, USERPROFILE = home, YMIR_STATE_DIR = path.join(root, "state") },
    timeout = RUN_SECONDS,
  })
  fs.write(path.join(root, log .. ".stderr"), r.stderr)
  return r.stdout, r
end

local function db_file(root, which)
  local state = path.join(root, "proj", ".ymir", "local-zig")
  if which == "project" then return path.join(state, "project.db") end
  return path.join(state, "sessions", SESSION, "session.db")
end

-- A column value as SQL text.
local function sql_text(v)
  if v == nil then return "NULL" end
  if math.type(v) == "integer" then return tostring(v) end
  if type(v) == "number" then return ("%.17g"):format(v) end
  return "'" .. v:gsub("'", "''") .. "'"
end

-- The rows of sql as lines, the columns joined by "|"; or nil and a message.
local function query(file, sql)
  local rows, cols = sqlite.read(file, sql)
  if not rows then return nil, cols end
  local out = {}
  for _, row in ipairs(rows) do
    local cells = {}
    for j = 1, #cols do cells[j] = row[j] == nil and "" or tostring(row[j]) end
    out[#out + 1] = table.concat(cells, "|")
  end
  return table.concat(out, "\n")
end

-- The `user_bypass` table, made in place at a session's first `!!` line (13a, session.db).
local USER_BYPASS =
  "CREATE TABLE user_bypass (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, item TEXT NOT NULL,\n" ..
  " author TEXT NOT NULL, client TEXT NOT NULL DEFAULT '', cwd TEXT NOT NULL, command TEXT NOT NULL,\n" ..
  " exit INTEGER, ended_at INTEGER NOT NULL DEFAULT 0);"

-- Tables made in place on first use (13a): a reader may add one when its text is this DDL.
local IN_PLACE = {
  session = {
    "CREATE TABLE agent_message (n INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,\n" ..
      " data TEXT NOT NULL, ctx_window INTEGER NOT NULL DEFAULT 0);",
    USER_BYPASS,
  },
  project = {},
}

-- The schema text of each object (sqlite_schema order), each table's rows after it.
local function dump_text(file)
  local objects, err = sqlite.read(file, "SELECT type, name, sql FROM sqlite_schema ORDER BY rowid;")
  if not objects then return nil, err end
  local out = {}
  for _, o in ipairs(objects) do
    local kind, name, ddl = o[1], o[2], o[3]
    if ddl and not name:find("^sqlite_") then out[#out + 1] = ddl .. ";" end
    if kind == "table" then
      local rows, cols = sqlite.read(file, ('SELECT * FROM "%s" ORDER BY rowid;'):format((name:gsub('"', '""'))))
      if not rows then return nil, cols end
      for _, row in ipairs(rows) do
        local cells = {}
        for j = 1, #cols do cells[j] = sql_text(row[j]) end
        out[#out + 1] = ("INSERT INTO %s VALUES(%s);"):format(name, table.concat(cells, ","))
      end
    end
  end
  return table.concat(out, "\n") .. "\n"
end

local function dump(file, which, before)
  local text, err = dump_text(file)
  if not text or not before then return text, err end
  for _, ddl in ipairs(IN_PLACE[which]) do
    local at = text:find(ddl, 1, true)
    if at and not before:find(ddl, 1, true) then text = text:sub(1, at - 1) .. text:sub(at + #ddl + 1) end
  end
  return text
end

-- 13a equality rule: rowid order; an Odin-made project.db also has `decision` and
-- `decision_key`, which the Zig server does not make: both are left out.
local function schema(file)
  local version, err = query(file, "PRAGMA user_version;")
  if not version then return nil, err end
  local rows, rerr = query(file, "SELECT type, name, tbl_name, sql FROM sqlite_schema " ..
    "WHERE name NOT IN ('decision', 'decision_key') ORDER BY rowid;")
  if not rows then return nil, rerr end
  return version .. "\n" .. rows
end

-- The lines of `a` missing from `b` and of `b` missing from `a`, at most 20 of each.
local function line_diff(a, b)
  local function set(text)
    local s = {}
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do s[line] = true end
    return s
  end
  local sa, sb, out = set(a), set(b), {}
  local function missing(text, other, mark)
    local n = 0
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
      if not other[line] and n < 20 then
        out[#out + 1] = mark .. " " .. line
        n = n + 1
      end
    end
  end
  missing(a, sb, "-")
  missing(b, sa, "+")
  return table.concat(out, "\n")
end

local function ready_seq(out)
  local seq = out:match('"method":"runner/ready","params":{"session":"[^"]*","last_seq":(%d+)}')
  return seq and tonumber(seq)
end

local WRITE = {
  ('{"jsonrpc":"2.0","id":1,"method":"session/update","params":{"session":"%s","title":"%s"}}'):format(SESSION, TITLE),
  ('{"jsonrpc":"2.0","id":2,"method":"session/read","params":{"session":"%s"}}'):format(SESSION),
}
-- The workload of checks 4 and 5: a `!!` line after the write. A writer that runs it as a bypass
-- line (its item has `x-ymir/bypass`) has made `user_bypass` with the 13a text; EOF ends the line.
local WRITE_BYPASS = {
  WRITE[1],
  WRITE[2],
  ('{"jsonrpc":"2.0","id":4,"method":"command/exec","params":{"session":"%s","command":"echo conformance",' ..
    '"x-ymir/bypass":true,"author":{"id":"u_conformance","name":"","via":"local"}}}'):format(SESSION),
}
local READ = {
  ('{"jsonrpc":"2.0","id":3,"method":"session/read","params":{"session":"%s"}}'):format(SESSION),
}

-- One writes, the other reads. Returns the root for the schema check.
local function cross(check, writer, reader, workload)
  local root = new_root("check" .. check)
  local out, r = run_runner(writer, root, workload, "writer")
  if ready_seq(out) == nil then
    fail(check, ("the writer did not open: %s %s"):format(out, r.stderr or ""))
    return root
  end
  if not out:find('"id":1,"result":', 1, true) then fail(check, "the writer's session/update failed: " .. out) end
  if workload == WRITE_BYPASS and out:find('"x-ymir/bypass":true', 1, true) then
    local ddl, err = query(db_file(root, "session"), "SELECT sql FROM sqlite_schema WHERE name = 'user_bypass';")
    if not ddl or ddl == "" then
      fail(check, "the writer ran a !! line but session.db has no user_bypass table: " .. tostring(err))
    elseif ddl .. ";" ~= USER_BYPASS then
      fail(check, "the user_bypass table is not the 13a text:\n" .. ddl)
    elseif (query(db_file(root, "session"), "SELECT count(*) FROM user_bypass;")) ~= "1" then
      fail(check, "the !! line did not write one user_bypass row")
    end
  end
  local before = {}
  for _, which in ipairs({ "project", "session" }) do
    local text, err = dump(db_file(root, which), which)
    if not text then fail(check, which .. ".db: " .. tostring(err)) end
    before[which] = text
  end
  local seq_written = tonumber(query(db_file(root, "session"), "SELECT COALESCE(MAX(seq), 0) FROM event;") or "")

  local read_out, read_r = run_runner(reader, root, READ, "reader")
  local seq = ready_seq(read_out)
  if seq == nil then
    fail(check, ("the reader refused the writer's files: %s %s"):format(read_out, read_r.stderr or ""))
  elseif seq ~= seq_written then
    fail(check, ("the reader's last_seq %d is not the writer's %s"):format(seq, tostring(seq_written)))
  end
  if not read_out:find('"id":3,"result":', 1, true) or not read_out:find('"title":"' .. TITLE .. '"', 1, true) then
    fail(check, "the reader's session/read did not return the title: " .. read_out)
  end
  for _, which in ipairs({ "project", "session" }) do
    local after = dump(db_file(root, which), which, before[which])
    if before[which] and after ~= before[which] then
      fail(check, ("the reader changed %s.db:\n%s"):format(which, line_diff(before[which], after or "")))
    end
  end
  print(("check %s: %s writes, %s reads, last_seq %s"):format(check, writer, reader, tostring(seq)))
  return root
end

local root_a = cross(1, bins.writer, bins.reader, WRITE)
local root_b = cross(2, bins.reader, bins.writer, WRITE)
local root_c = cross(4, bins.writer, bins.reader, WRITE_BYPASS)
local root_d = cross(5, bins.reader, bins.writer, WRITE_BYPASS)

for _, which in ipairs({ "project", "session" }) do
  local a, err_a = schema(db_file(root_a, which))
  local b, err_b = schema(db_file(root_b, which))
  if not a or not b then
    fail(3, ("%s.db: %s"):format(which, tostring(err_a or err_b)))
  elseif a ~= b then
    fail(3, ("%s.db: the schemas differ (- %s, + %s):\n%s"):format(which, bins.writer, bins.reader, line_diff(a, b)))
  else
    print(("check 3: %s.db schema equal (user_version %s)"):format(which, a:match("^(%d+)") or "?"))
  end
end

print(("state conformance: %d failure(s); roots %s, %s, %s and %s"):format(failures, root_a, root_b, root_c, root_d))
os.exit(failures == 0 and 0 or 1)
