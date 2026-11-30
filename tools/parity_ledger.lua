-- The parity ledger check: every reference test case has a reviewed disposition, and each
-- mapping names a Zig test that exists.
--
--   ymir-server script tools/parity_ledger.lua [BIN] [--scope AREA,...] [--test-log FILE]
--
-- --test-log FILE checks every mapped and verified test in scope (all areas by default).
-- Run the matching compiled Zig test binary with stderr redirected to FILE; require exit 0.
-- Its non-TTY output lists "N/M module.test.name...OK" and ends with "All M tests passed.".
-- Module components match the end of the repo path (policy.check -> policy/check.zig).
-- Alternatively supply one clean build summary with "PASS<TAB>repo/path.zig:decoded test name"
-- records from that run. A summary alone does not identify tests. Do not combine runs.
-- Every verified row must cite a commit: a standalone 7-40 digit hex SHA.
-- BIN (the binary path that `zig build parity_ledger` passes) is not used.
-- Run it from the repository root. It reads docs/parity/ledger*.tsv (the ledger) and
-- docs/parity/discovered*.tsv (the reference cases found from the reference runners). Each file
-- is TSV with this header line, then one row per reference case:
--
--   area  id  input  assertions  zig_test  status  evidence
--
-- - area: one of AREAS below.
-- - id: the reference case, "<package>/<test>[/<row>]"; unique over all ledger files.
-- - zig_test: "<file>:<test name>[#case]", several joined by " ; "; each must name a test in that
--   file. Only the two golden runners with case lists below support #case. Required for mapped and verified.
--   "case:<id>" names a two-binary codemode_parity case instead: <id> must be the id of exactly one line
--   of tools/codemode_cases.jsonl and must not be a known case (tools/codemode_parity_known.jsonl);
--   anything else is "no Zig test". --test-log does not check a case.
-- - status: one of STATUSES below. evidence is required for verified, differs, blocked and
--   excluded: the commit and log, the decision, the platform, or the reason.
--
-- It fails (exit 1) when a file has a bad header or row, an id repeats, an area or a status is
-- unknown, a required field is empty or a named Zig test does not exist. With --scope it also
-- fails when a scoped area has no row (an empty selection), a row that is unreviewed or missing,
-- or a discovered case that no ledger file holds. It prints per area: the rows per status, the
-- inventory coverage (rows reviewed / all rows) and the verified parity (verified / rows that
-- need the same behavior: all but differs and excluded). A row whose id starts with "design/" is a
-- Zig design requirement beyond the reference: it is checked the same way and counted apart, never
-- in the parity numbers. Exit 2 on a usage error.

local AREAS = {}
for _, a in ipairs({
  "agent", "lua", "host", "wire", "runner", "cli", "store", "platform", "sandbox", "workers",
  "lessons", "providers", "plugin", "mcp", "checks", "git", "search", "syntax", "settings", "ui",
  "gui", "tools", "codemode", "harness", "policy",
}) do AREAS[a] = true end
local STATUSES = {
  unreviewed = true, missing = true, mapped = true, verified = true, differs = true,
  blocked = true, excluded = true,
}
local NEEDS_EVIDENCE = { verified = true, differs = true, blocked = true, excluded = true }
local NEEDS_TEST = { mapped = true, verified = true }
local HEADER = "area\tid\tinput\tassertions\tzig_test\tstatus\tevidence"
local DIR = "docs/parity"
local ROWS_MAX = 100000
local USAGE = "usage: ymir-server script tools/parity_ledger.lua [BIN] [--scope AREA,...] [--test-log FILE]\n"

local scope = {}
local test_log
local at = 1
if arg[1] and arg[1]:sub(1, 2) ~= "--" then at = 2 end
while arg[at] do
  if arg[at] == "--scope" and arg[at + 1] then
    if ("," .. arg[at + 1] .. ","):find(",,", 1, true) then
      io.stderr:write(USAGE)
      os.exit(2)
    end
    for a in arg[at + 1]:gmatch("[^,]+") do
      if not AREAS[a] then
        io.stderr:write("parity_ledger: unknown area " .. a .. "\n")
        os.exit(2)
      end
      scope[a] = true
    end
    at = at + 2
  elseif arg[at] == "--test-log" and arg[at + 1] and not test_log then
    test_log = arg[at + 1]
    at = at + 2
  else
    io.stderr:write(USAGE)
    os.exit(2)
  end
end

local problems = {}
local function problem(text)
  problems[#problems + 1] = text
end

-- Do not infer test identities from a count of skips. A log with no test count (cached
-- steps only), more than one summary, or any skipped or failed test is not a clean run.
local passed, runner_passed = {}, {}
if test_log then
  local data = fs.read(test_log)
  local count, records, trailers = 0, 0, 0
  local total
  for line in (data or ""):gmatch("[^\r\n]+") do
    local index, size, result = line:match("^(%d+)/(%d+) (.*)$")
    if index then
      records = records + 1
      total = total or tonumber(size)
      if tonumber(index) ~= records or tonumber(size) ~= total or trailers > 0 or
          not result:match("%.%.%.OK$") then
        problem(test_log .. ": not a complete passing runner record: " .. line)
      end
      -- Unnamed declarations (module.test_0) also count towards the total.
      local module, name = result:match("^([%w_.-]+)%.test%.(.-)%.%.%.OK$")
      if module then runner_passed[module:gsub("%.", "/") .. ".zig:" .. name] = true end
    elseif line:match("^All %d+ tests passed%.$") then
      trailers = trailers + 1
      if tonumber(line:match("%d+")) ~= records or records ~= total then
        problem(test_log .. ": incomplete test binary output")
      end
    elseif line:match("^%d+ passed;") or line:match("^%d+ tests leaked memory%.") or
        line:match("^%d+ errors were logged%.") then
      problem(test_log .. ": " .. line)
    end
    local ref = line:match("^PASS\t(.+)$")
    if ref then passed[ref] = true end
    if line:match("^Build Summary:") then
      count = count + 1
      local ok, steps, ran, total = line:match(
        "^Build Summary: (%d+)/(%d+) steps succeeded; (%d+)/(%d+) tests passed$")
      if not ok or ok ~= steps or ran ~= total or tonumber(total) == 0 then
        problem(test_log .. ": not a complete skip-free test run: " .. line)
      end
    end
  end
  if records > 0 or trailers > 0 then
    if trailers ~= 1 or count ~= 0 or next(passed) then problem(test_log .. ": expected one test binary run") end
  elseif count ~= 1 then
    problem(test_log .. ": expected one build summary, got " .. count)
  end
end

-- The rows of one TSV file, each a table of the seven fields.
local function rows_of(file)
  local text, err = fs.read(file)
  if not text then
    problem(file .. ": " .. tostring(err))
    return {}
  end
  local rows = {}
  local n = 0
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if n > ROWS_MAX then
      problem(file .. ": more than " .. ROWS_MAX .. " lines")
      break
    end
    local line = raw:gsub("\r$", "")
    if n == 1 then
      if line ~= HEADER then problem(file .. ":1: the header is not: " .. HEADER) end
    elseif line ~= "" then
      local f = {}
      for field in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = field end
      if #f ~= 7 then
        problem(("%s:%d: %d fields, not 7"):format(file, n, #f))
      else
        rows[#rows + 1] = {
          file = file, line = n, area = f[1], id = f[2], input = f[3], assertions = f[4],
          zig_test = f[5], status = f[6], evidence = f[7],
        }
      end
    end
  end
  return rows
end

-- The test names of each Zig file, read once.
local tests_of = {}
local function has_test(file, name)
  if tests_of[file] == nil then
    local text = fs.read(file)
    local names = false
    if text then
      names = {}
      for body in ("\n" .. text):gmatch('\ntest "([^\r\n]*)') do
        local start, at = 1, 1
        local parts = {}
        while true do
          local stop = body:find('["\\]', at)
          if not stop then break end
          parts[#parts + 1] = body:sub(start, stop - 1)
          if body:sub(stop, stop) == '"' then
            names[table.concat(parts)] = true
            break
          end
          local escaped = body:sub(stop + 1, stop + 1)
          parts[#parts + 1] = (escaped == '"' or escaped == '\\') and escaped or ('\\' .. escaped)
          start, at = stop + 2, stop + 2
        end
      end
    end
    tests_of[file] = names
  end
  return tests_of[file] and tests_of[file][name] == true
end

-- These two tests iterate their embedded JSONL files. VM numbers nonempty records
-- from one; text skips the tree header and identifies each remaining record by name.
local GOLDEN = "server/src/codemode/testdata/"
local lists = {
  ["server/src/codemode/vm_golden_test.zig:codemode vm_golden: the recorded scripts give the recorded text and calls"] = "vm_golden.jsonl",
  ["server/src/runner/codemode_text_golden_test.zig:codemode text golden: each case gives the recorded provider text and is_error"] = "codemode_text/golden.jsonl",
}
local cases = {}
local function has_case(ref, case)
  local list = lists[ref]
  if not list then return false end
  if not cases[list] then
    local ids, n = {}, 0
    for line in (fs.read(GOLDEN .. list) or ""):gmatch("[^\r\n]+") do
      n = n + 1
      if list == "vm_golden.jsonl" then
        ids[tostring(n)] = true
      elseif n > 1 then
        local row = json.decode(line)
        if row and row.name then ids[row.name] = true end
      end
    end
    cases[list] = ids
  end
  return cases[list][case]
end

-- The codemode_parity cases: an id counts when exactly one line of CASES_FILE has it and no record
-- of KNOWN_FILE (an approved difference, "registry/<id>" with an optional "@arm") names it.
local CASES_FILE = "tools/codemode_cases.jsonl"
local KNOWN_FILE = "tools/codemode_parity_known.jsonl"
local parity_ids, known_ids
local function ids_of(file)
  local ids = {}
  for line in (fs.read(file) or ""):gmatch("[^\r\n]+") do
    local ok, row = pcall(json.decode, line)
    if ok and type(row) == "table" and type(row.id) == "string" then ids[#ids + 1] = row.id end
  end
  return ids
end
local function parity_case(id)
  if not parity_ids then
    parity_ids, known_ids = {}, {}
    for _, case in ipairs(ids_of(CASES_FILE)) do parity_ids[case] = (parity_ids[case] or 0) + 1 end
    for _, known in ipairs(ids_of(KNOWN_FILE)) do
      local base = known:match("^registry/([^@]+)")
      if base then known_ids[base] = true end
    end
  end
  return parity_ids[id] == 1 and not known_ids[id]
end

local function cites_commit(evidence)
  for token in evidence:gmatch("[%w_]+") do
    if #token >= 7 and #token <= 40 and token:match("^%x+$") then return true end
  end
  return false
end

-- The GUI ledgers keep their own formats: a row per reference procedure or wire use, not per
-- reference test case. Each is checked with its own header, field count, status set and
-- "<file>:<line>" reference, and its counts print apart from the areas.
local GUI_LEDGERS = {
  ["ledger_gui.tsv"] = {
    header = "ref_file:line\tref_proc\twhat_it_does\ti18n_keys\tzig_where\tstatus\tlane\tnote",
    status = 6, statuses = { "done", "partial", "missing", "out" },
  },
  ["ledger_gui_wire.tsv"] = {
    header = "ref_gui_file:line\tref_method_or_event\tfields_used\tzig_status\tzig_where\tgui_lane\tnote",
    status = 4, statuses = { "present", "missing" },
  },
}
local function check_gui_ledger(file, spec)
  local text, err = fs.read(file)
  if not text then
    problem(file .. ": " .. tostring(err))
    return
  end
  local width = select(2, spec.header:gsub("\t", "\t")) + 1
  local known, counts, n = {}, {}, 0
  for _, s in ipairs(spec.statuses) do known[s], counts[s] = true, 0 end
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if n > ROWS_MAX then
      problem(file .. ": more than " .. ROWS_MAX .. " lines")
      break
    end
    local line = raw:gsub("\r$", "")
    if n == 1 then
      if line ~= spec.header then problem(file .. ":1: the header is not: " .. spec.header) end
    elseif line ~= "" then
      local f = {}
      for field in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = field end
      local where = ("%s:%d"):format(file, n)
      if #f ~= width then
        problem(("%s: %d fields, not %d"):format(where, #f, width))
      else
        if not f[1]:match("^[^%s:]+:%d+") then problem(where .. ": no reference file:line") end
        if known[f[spec.status]] then
          counts[f[spec.status]] = counts[f[spec.status]] + 1
        else
          problem(where .. ": unknown status " .. f[spec.status])
        end
      end
    end
  end
  local parts = {}
  for _, s in ipairs(spec.statuses) do parts[#parts + 1] = s .. " " .. counts[s] end
  print(("%s: %s"):format(file, table.concat(parts, ", ")))
end

local names = fs.list(DIR)
if not names then
  io.stderr:write("parity_ledger: no folder " .. DIR .. "\n")
  os.exit(2)
end
local ledger, discovered = {}, {}
local seen, area_of = {}, {}
for _, name in ipairs(names) do
  if GUI_LEDGERS[name] then
    check_gui_ledger(path.join(DIR, name), GUI_LEDGERS[name])
  elseif name:match("%.tsv$") and name:match("^ledger") then
    for _, row in ipairs(rows_of(path.join(DIR, name))) do
      local where = ("%s:%d"):format(row.file, row.line)
      if seen[row.id] then problem(where .. ": the id " .. row.id .. " is also at " .. seen[row.id]) end
      seen[row.id] = where
      area_of[row.id] = row.area
      if not AREAS[row.area] then problem(where .. ": unknown area " .. row.area) end
      if not STATUSES[row.status] then problem(where .. ": unknown status " .. row.status) end
      if row.id == "" then problem(where .. ": no id") end
      if NEEDS_EVIDENCE[row.status] and row.evidence == "" then
        problem(where .. ": " .. row.status .. " needs evidence")
      end
      if NEEDS_TEST[row.status] and row.zig_test == "" then
        problem(where .. ": " .. row.status .. " needs a Zig test")
      end
      local check_run = test_log and NEEDS_TEST[row.status] and (not next(scope) or scope[row.area])
      if row.status == "verified" and not cites_commit(row.evidence) then
        problem(where .. ": verified evidence needs a commit")
      end
      for ref in (row.zig_test .. " ; "):gmatch("(.-) ; ") do
        local parity = ref:match("^case:(.+)$")
        if parity then
          if not parity_case(parity) then problem(where .. ": no Zig test " .. ref) end
        elseif ref ~= "" then
          local base, case = ref:match("^([^#]+)#(.*)$")
          if base and not has_case(base, case) then problem(where .. ": no Zig case " .. ref) end
          base = base or ref
          local file, test = base:match("^([^:]+):(.+)$")
          if check_run and not passed[base] then
            local tail = file
            while tail and not runner_passed[tail .. ":" .. test] do tail = tail:match("^[^/]+/(.+)$") end
            if not tail then problem(where .. ": not passed in log: " .. base) end
          end
          if not file or not has_test(file, test) then
            problem(where .. ": no Zig test " .. ref)
          end
        end
      end
      ledger[#ledger + 1] = row
    end
  elseif name:match("%.tsv$") and name:match("^discovered") then
    for _, row in ipairs(rows_of(path.join(DIR, name))) do discovered[#discovered + 1] = row end
  end
end

-- A discovery is a denominator, not evidence. Join by ID once. Owners need only add a ledger row.
local found = {}
for _, row in ipairs(discovered) do
  if found[row.id] then problem(row.file .. ": duplicate discovery " .. row.id) end
  found[row.id] = true
  if not AREAS[row.area] or row.id == "" then problem(row.file .. ": invalid discovery " .. row.id) end
  if area_of[row.id] and area_of[row.id] ~= row.area then problem(row.file .. ": area mismatch for " .. row.id) end
  if not seen[row.id] then
    row.status = "unreviewed"
    ledger[#ledger + 1] = row
  end
end

-- The counts per area, in area order.
local counts = {}
local order = {}
for _, row in ipairs(ledger) do
  local key = row.area
  if row.id:sub(1, 7) == "design/" then key = row.area .. " (design)" end
  local c = counts[key]
  if not c then
    c = { all = 0 }
    for s in pairs(STATUSES) do c[s] = 0 end
    counts[key] = c
    order[#order + 1] = key
  end
  c.all = c.all + 1
  if STATUSES[row.status] then c[row.status] = c[row.status] + 1 end
  if scope[row.area] and (row.status == "unreviewed" or row.status == "missing") then
    problem(("%s:%d: %s is %s"):format(row.file, row.line, row.id, row.status))
  end
end
for a in pairs(scope) do
  if not counts[a] then problem("the area " .. a .. " selects no row") end
end

table.sort(order)
for _, a in ipairs(order) do
  local c = counts[a]
  local need = c.all - c.differs - c.excluded
  print(("%s: %d rows; verified %d, mapped %d, differs %d, blocked %d, excluded %d, missing %d, " ..
    "unreviewed %d; inventory %d/%d; verified parity %d/%d"):format(a, c.all, c.verified, c.mapped,
    c.differs, c.blocked, c.excluded, c.missing, c.unreviewed, c.all - c.unreviewed, c.all,
    c.verified, need))
end
for _, p in ipairs(problems) do io.stderr:write("parity_ledger: " .. p .. "\n") end
if #problems > 0 then
  print(("parity_ledger: %d problems"):format(#problems))
  os.exit(1)
end
print("parity_ledger: ok")
