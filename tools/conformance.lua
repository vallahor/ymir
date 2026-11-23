-- Conformance of the script entry: runs each Lua file of the corpus folders with
-- `ymir-server script` and compares what it printed with the file's .expected.
--
--   ymir-server script tools/conformance.lua BIN [NAME...]
--
-- BIN is the ymir-server binary under test; each run gets it as arg[1]. NAME limits the run to the files whose name
-- contains it. A run's output is its stdout, then its stderr, then "--exit N". Addresses
-- ("table: 0x1f..."), which differ per run, are compared as "ADDR".
-- Exit 0 when every file passes, 1 when one fails, 2 on a usage error.

local bin = arg[1]
if not bin then
  io.stderr:write("usage: ymir-server script tools/conformance.lua BIN [NAME...]\n")
  os.exit(2)
end
if not path.dir(bin):find("[/\\]") and not bin:find("[/\\]") then
  -- a bare name would be searched on PATH; the runs start in the corpus folder
  bin = path.join(fs.cwd(), bin)
elseif not (bin:sub(1, 1) == "/" or bin:find("^%a:")) then
  bin = path.join(fs.cwd(), bin)
end

-- The corpus folders, from the repository root.
local suites = {
  "server/tests/parity", -- the evaluator corpus (Lua semantics, base libraries, errors)
  "server/tests/script", -- the script library
}

-- A run longer than this fails: a loop that does not end.
local run_seconds_max = 180

local filters = {}
for i = 2, #arg do filters[#filters + 1] = arg[i] end

local selected = {}
local function wanted(name)
  if #filters == 0 then return true end
  local keep = false
  for i, f in ipairs(filters) do
    if name:find(f, 1, true) then
      selected[i] = true
      keep = true
    end
  end
  return keep
end

local function normalise(s)
  s = s:gsub("\r\n", "\n")
  return (s:gsub("%f[%w_.]([%a_][%w_.]*): 0x%x+", "%1: ADDR"))
end

local function lines(s)
  local t = {}
  for l in (s .. "\n"):gmatch("(.-)\n") do t[#t + 1] = l end
  return t
end

local function first_difference(name, want, got)
  local a, b = lines(want), lines(got)
  for i = 1, math.max(#a, #b) do
    if a[i] ~= b[i] then
      -- concatenation: a line may hold zero bytes
      print("FAIL " .. name .. " line " .. i .. "\n  expected: " .. (a[i] or "<end>"):sub(1, 200)
        .. "\n  got:      " .. (b[i] or "<end>"):sub(1, 200))
      return
    end
  end
end

local function check(dir, name)
  local want, why = fs.read(path.join(dir, name .. ".expected"))
  if not want then
    print("FAIL " .. name .. ": " .. why)
    return false
  end
  local r = proc.run({ bin, "script", name .. ".lua", bin }, { cwd = dir, timeout = run_seconds_max })
  if not r.started then
    print("FAIL " .. name .. ": " .. r.error)
    return false
  end
  if r.timed_out or r.exit == nil then
    print("FAIL " .. name .. ": " .. (r.error or "the run did not exit"))
    return false
  end
  local got = r.stdout .. r.stderr .. "--exit " .. r.exit .. "\n"
  if normalise(want) == normalise(got) then return true end
  first_difference(name, normalise(want), normalise(got))
  return false
end

local pass, total = 0, 0
for _, dir in ipairs(suites) do
  local names, why = fs.list(dir)
  if not names then
    print("FAIL " .. dir .. ": " .. why)
    os.exit(1)
  end
  for _, file in ipairs(names) do
    local name = file:match("^(.*)%.lua$")
    if name and wanted(name) then
      total = total + 1
      if check(dir, name) then pass = pass + 1 end
    end
  end
end
for i, filter in ipairs(filters) do
  if not selected[i] then
    io.stderr:write("conformance: no case for " .. filter .. "\n")
    os.exit(2)
  end
end
if total == 0 then
  io.stderr:write("conformance: no case\n")
  os.exit(2)
end
print(("conformance: %d of %d pass"):format(pass, total))
os.exit(pass == total and 0 or 1)
