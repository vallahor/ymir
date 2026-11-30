-- The reference test gate: every Zig test that a branch adds or changes names its reference
-- test, or says why there is none.
--
--   ymir-server script tools/reference_tests.lua [BIN] BASE [REFERENCE_REPO]
--
-- BIN (the binary path that `zig build reference_tests` passes) is not used. Run it from the
-- repository root. It reads the added lines of `git diff BASE...HEAD` in the .zig files under
-- server/ and ui/, without server/vendor (third-party sources, not tests). Each `test "..."`
-- block that holds an added line needs, inside the block or
-- in the 3 lines above it, `reference: <path>:<line>` (the file at REV) or
-- `no reference test: <text>`. With REFERENCE_REPO (default DEFAULT_REPO when it exists) each
-- reference must name a file at REV that has the line (read only: git cat-file and git show).
-- It prints one line per test without a marker and per bad reference, then the ledger counts
-- per docs/parity/ledger_*.tsv (status column 6) and the totals.
-- Exit 1 when a test has no marker or a bad reference, 0 otherwise, 2 on a usage error.

local REV = "a0301b53d"
local DEFAULT_REPO = "/Users/vallahor/projects/odin/ymir"
local ROOTS = { "server", "ui" }
local ABOVE_LINES = 3
local FILES_MAX = 10000
local LINES_MAX = 1000000
local GIT_SECONDS_MAX = 60
local LEDGER_DIR = "docs/parity"
local STATUSES = { "verified", "missing", "differs", "excluded", "blocked" }
local USAGE = "usage: ymir-server script tools/reference_tests.lua [BIN] BASE [REFERENCE_REPO]\n"

local at = 1
-- The build step passes its binary first: an existing file before a second argument.
if arg[2] and fs.exists(arg[1]) then at = 2 end
local base, repo = arg[at], arg[at + 1]
if not base or base == "" or arg[at + 2] then
  io.stderr:write(USAGE)
  os.exit(2)
end
if not repo and fs.exists(DEFAULT_REPO) then repo = DEFAULT_REPO end

local function git(argv)
  local full = { "git" }
  for _, a in ipairs(argv) do full[#full + 1] = a end
  return proc.run(full, { timeout = GIT_SECONDS_MAX })
end

local function lines_of(text)
  local out = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    if #out >= LINES_MAX then break end
    out[#out + 1] = line
  end
  return out
end

-- The added lines of each changed file (new side numbers), from a diff without context.
local diff_argv = { "diff", "--no-color", "--no-ext-diff", "-U0", base .. "...HEAD", "--" }
for _, r in ipairs(ROOTS) do diff_argv[#diff_argv + 1] = r end
-- Third-party sources hold no tests, and their headers make the diff larger than one match call.
diff_argv[#diff_argv + 1] = ":(exclude)server/vendor"
local diff = git(diff_argv)
if diff.exit ~= 0 then
  io.stderr:write("reference_tests: git diff " .. base .. "...HEAD: " .. (diff.stderr or "")
    .. "\n")
  os.exit(2)
end
local added, order = {}, {}
local file
for _, line in ipairs(lines_of(diff.stdout or "")) do
  local name = line:match("^%+%+%+ b/(.+)$")
  if name then
    file = name:match("%.zig$") and name or nil
    if file and not added[file] then
      if #order >= FILES_MAX then
        io.stderr:write("reference_tests: more than " .. FILES_MAX .. " files\n")
        os.exit(2)
      end
      added[file] = {}
      order[#order + 1] = file
    end
  elseif line:match("^%+%+%+ ") then
    file = nil
  elseif file then
    local start, count = line:match("^@@ %-[%d,]+ %+(%d+),?(%d*) @@")
    if start then
      local first, n = tonumber(start), tonumber(count ~= "" and count or "1")
      for i = first, first + n - 1 do added[file][i] = true end
    end
  end
end

-- The line count of each reference file at REV, read once; false when the file is absent.
local ref_lines = {}
local function reference_lines(ref_path)
  if ref_lines[ref_path] == nil then
    local spec = REV .. ":" .. ref_path
    local present = git({ "-C", repo, "cat-file", "-e", spec })
    local count = false
    if present.exit == 0 then
      local shown = git({ "-C", repo, "show", spec })
      if shown.exit == 0 then
        local text = shown.stdout or ""
        count = select(2, text:gsub("\n", "\n"))
        if text ~= "" and text:sub(-1) ~= "\n" then count = count + 1 end
      end
    end
    ref_lines[ref_path] = count
  end
  return ref_lines[ref_path]
end

-- The marker of a block: "none", "skip" (no reference test), or the reference path and line.
local function marker_of(lines, from, to)
  for i = math.max(1, from), to do
    local line = lines[i]
    local p, n = line:match("reference: %x+:([^%s:]+):(%d+)")
    if not p then p, n = line:match("reference: ([^%s:]+):(%d+)") end
    if p and not line:find("no reference test:", 1, true) then return "ref", p, tonumber(n) end
    if line:match("no reference test: *%S") then return "skip" end
  end
  return "none"
end

local unmarked, bad, checked = 0, 0, 0
for _, name in ipairs(order) do
  local shown = git({ "show", "HEAD:" .. name })
  if shown.exit == 0 then
    local lines = lines_of(shown.stdout or "")
    local i = 1
    while i <= #lines do
      local indent, title = lines[i]:match('^(%s*)test "(.-)" {%s*$')
      if indent then
        local last = #lines
        for j = i + 1, #lines do
          if lines[j] == indent .. "}" then
            last = j
            break
          end
        end
        local touched = false
        for j = i, last do
          if added[name][j] then
            touched = true
            break
          end
        end
        if touched then
          checked = checked + 1
          local where = ('%s:%d: test "%s"'):format(name, i, title)
          local kind, p, n = marker_of(lines, i - ABOVE_LINES, last)
          if kind == "none" then
            unmarked = unmarked + 1
            print(where .. ": no reference line")
          elseif kind == "ref" and repo then
            local count = reference_lines(p)
            if not count then
              bad = bad + 1
              print(("%s: bad reference %s:%d: no such file at %s"):format(where, p, n, REV))
            elseif n < 1 or n > count then
              bad = bad + 1
              print(("%s: bad reference %s:%d: the file has %d lines"):format(where, p, n, count))
            end
          end
        end
        i = last + 1
      else
        i = i + 1
      end
    end
  end
end
print(("reference_tests: %d changed tests, %d without a reference line, %d bad references%s")
  :format(checked, unmarked, bad, repo and "" or " (no reference repo: references not checked)"))

-- The ledger counts per file and the totals.
local totals = {}
for _, s in ipairs(STATUSES) do totals[s] = 0 end
local function counts_line(label, c)
  local parts = {}
  for _, s in ipairs(STATUSES) do parts[#parts + 1] = s .. " " .. c[s] end
  print(label .. ": " .. table.concat(parts, ", "))
end
local names = fs.list(LEDGER_DIR) or {}
table.sort(names)
for _, ledger in ipairs(names) do
  if ledger:match("^ledger_.*%.tsv$") then
    local c = {}
    for _, s in ipairs(STATUSES) do c[s] = 0 end
    local text = fs.read(path.join(LEDGER_DIR, ledger)) or ""
    local rows = lines_of(text)
    for k = 2, #rows do
      local f = {}
      for field in (rows[k] .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = field end
      local status = f[6]
      if status and c[status] then
        c[status] = c[status] + 1
        totals[status] = totals[status] + 1
      end
    end
    counts_line(path.join(LEDGER_DIR, ledger), c)
  end
end
counts_line("total", totals)
if unmarked > 0 or bad > 0 then os.exit(1) end
