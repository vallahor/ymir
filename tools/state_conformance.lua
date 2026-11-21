-- State conformance between two server binaries (docs: 13-state-layout section 4).
--
--   ymir-server script tools/state_conformance.lua --writer BIN --reader BIN
--
-- 1. The writer makes a state folder (a private root under /tmp, one project, one session
--    with one durable event). The reader opens the project and session files with its runner,
--    reads the session and closes. The files keep their contents (WAL checkpoints aside).
-- 2. The same with the roles swapped.
-- 3. After the same workload on both binaries, project.db and session.db have the same
--    user_version and the same sqlite_schema rows.
--
-- The worker run, plan and lesson parts join in P7, the consent rows in P8.
-- Each run gets a private HOME and YMIR_STATE_DIR under its /tmp root, never ~/.ymir.
-- The runner reads its requests from stdin and proc.run gives no stdin, so each run goes
-- through /bin/sh with a request file; the schema reads use the sqlite3 program. Both are
-- POSIX only: the runs on Windows are deferred with the platform checks.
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
  if bin:sub(1, 1) ~= "/" then bins[role] = path.join(fs.cwd(), bin) end
end

local SESSION = "s_conformance"
local TITLE = "conformance"
local RUN_SECONDS = 60
local failures = 0

local function fail(check, text)
  failures = failures + 1
  print(("FAIL check %s: %s"):format(check, text))
end

local function quote(text)
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

local function sh(command)
  return proc.run({ "/bin/sh", "-c", command }, { timeout = RUN_SECONDS })
end

-- A fresh private root: HOME, the state root and the project.
local function new_root(label)
  local root = ("/tmp/ymir-state-conformance-%s-%d"):format(label, math.floor(time.now() * 1000))
  for _, sub in ipairs({ "home", "state", "proj" }) do
    local ok, err = fs.mkdir(path.join(root, sub))
    if not ok and err then error(err) end
  end
  return root
end

-- Runs a binary's runner on the root's project with these request lines; returns its stdout.
local function run_runner(bin, root, requests, log)
  local request_file = path.join(root, log .. ".requests")
  fs.write(request_file, table.concat(requests, "\n") .. "\n")
  local proj = path.join(root, "proj")
  local command = ("cd %s && HOME=%s YMIR_STATE_DIR=%s %s --run --root %s --session %s < %s 2> %s"):format(
    quote(proj), quote(path.join(root, "home")), quote(path.join(root, "state")), quote(bin),
    quote(proj), SESSION, quote(request_file), quote(path.join(root, log .. ".stderr")))
  local r = sh(command)
  return r.stdout, r
end

local function db_file(root, which)
  local state = path.join(root, "proj", ".ymir", "local")
  if which == "project" then return path.join(state, "project.db") end
  return path.join(state, "sessions", SESSION, "session.db")
end

local function sqlite(file, sql)
  local r = proc.run({ "sqlite3", "-readonly", file, sql }, { timeout = RUN_SECONDS })
  if not r.ok then return nil, r.error or r.stderr end
  return r.stdout
end

-- Tables made in place on first use (13a): a reader may add one when its text is this DDL.
local IN_PLACE = {
  session = {
    "CREATE TABLE agent_message (n INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,\n" ..
      " data TEXT NOT NULL, ctx_window INTEGER NOT NULL DEFAULT 0);",
  },
  project = {},
}

local function dump(file, which, before)
  local text, err = sqlite(file, ".dump")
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
  return sqlite(file, "PRAGMA user_version; SELECT type, name, tbl_name, sql FROM sqlite_schema " ..
    "WHERE name NOT IN ('decision', 'decision_key') ORDER BY rowid;")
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
local READ = {
  ('{"jsonrpc":"2.0","id":3,"method":"session/read","params":{"session":"%s"}}'):format(SESSION),
}

-- One writes, the other reads. Returns the root for the schema check.
local function cross(check, writer, reader)
  local root = new_root("check" .. check)
  local out, r = run_runner(writer, root, WRITE, "writer")
  if ready_seq(out) == nil then
    fail(check, ("the writer did not open: %s %s"):format(out, r.stderr or ""))
    return root
  end
  if not out:find('"id":1,"result":', 1, true) then fail(check, "the writer's session/update failed: " .. out) end
  local before = {}
  for _, which in ipairs({ "project", "session" }) do
    local text, err = dump(db_file(root, which), which)
    if not text then fail(check, which .. ".db: " .. tostring(err)) end
    before[which] = text
  end
  local seq_written = tonumber(sqlite(db_file(root, "session"), "SELECT COALESCE(MAX(seq), 0) FROM event;") or "")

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

local root_a = cross(1, bins.writer, bins.reader)
local root_b = cross(2, bins.reader, bins.writer)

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

print(("state conformance: %d failure(s); roots %s and %s"):format(failures, root_a, root_b))
os.exit(failures == 0 and 0 or 1)
