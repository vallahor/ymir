-- The codemode evaluator bench: the same Lua chunks on two evaluators, timed per process.
--
--   ymir-server script tools/codemode_bench.lua BIN BASE_BIN [REPS]
--
-- BIN is the ymir-server binary under test: it runs each chunk as `BIN script FILE`. BASE_BIN is
-- the evaluator it is compared with: it runs each chunk as `BASE_BIN lua FILE`. REPS (default 15)
-- is the number of paired runs per chunk; the pairs alternate their order (A B, then B A).
-- Build BIN with -Doptimize=ReleaseFast and run on a quiet machine.
--
-- Each chunk prints one result line; both arms must print the same text. Per chunk the bench
-- prints the median wall time of each arm, the speedup (base median over BIN median) and the
-- paired slowdown (BIN minus base, over base): its median and the upper limit of its 95 %
-- bootstrap interval (2,000 resamples, a fixed seed). A chunk whose upper limit is above 5 % is a
-- regression. Exit 0 when no chunk regresses and every output matches, 1 when one does, 2 on a
-- usage error. The runs use a private HOME and TMPDIR under .zig-cache.

local bin, base = arg[1], arg[2]
local reps = tonumber(arg[3] or "15")
if not bin or not base or not reps or reps < 2 or reps > 1000 then
  io.stderr:write("usage: ymir-server script tools/codemode_bench.lua BIN BASE_BIN [REPS]\n")
  os.exit(2)
end
local function absolute(p)
  if p:sub(1, 1) == "/" or p:sub(1, 1) == "\\" or p:find("^%a:") then return p end
  return path.join(fs.cwd(), p)
end
bin, base = absolute(bin), absolute(base)

local SLOWDOWN_MAX = 0.05
local RESAMPLES = 2000
local RUN_SECONDS_MAX = 120

-- The chunks: plain Lua 5.4 with print and json only, so both evaluators run them as they are.
local chunks = {
  { name = "empty", code = [[print("ok")]] },
  { name = "arith", code = [[
local s = 0
for i = 1, 3000000 do s = s + i % 7 * 3 - (i // 5) end
print(s)]] },
  { name = "float", code = [[
local s = 0.0
for i = 1, 1000000 do s = s + math.sin(i) * math.sqrt(i) end
print(string.format("%.3f", s))]] },
  { name = "tables", code = [[
local t = {}
for i = 1, 200000 do t[i] = (i * 7919) % 100003 end
table.sort(t)
local m = {}
for i = 1, #t do m["k" .. (t[i] % 1000)] = (m["k" .. (t[i] % 1000)] or 0) + 1 end
local n = 0
for _ in pairs(m) do n = n + 1 end
print(t[1], t[#t], n)]] },
  { name = "strings", code = [[
local parts = {}
for i = 1, 100000 do parts[#parts + 1] = string.format("%05d:%s", i, string.rep("x", i % 7)) end
local s = table.concat(parts, ",")
local count = 0
for w in s:gmatch("%d+") do count = count + 1 end
local r, k = s:gsub("x+", "y")
print(#s, count, k, s:find("12345", 1, true))]] },
  { name = "closures", code = [[
local function counter()
  local c = 0
  return function(d) c = c + d return c end
end
local f, total = counter(), 0
for i = 1, 1000000 do total = f(i % 3) end
print(total)]] },
  { name = "fib", code = [[
local function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end
print(fib(27))]] },
  { name = "json", code = [[
local items = {}
for i = 1, 2000 do items[i] = { id = i, name = "item" .. i, tags = { "a", "b" }, ok = i % 2 == 0 } end
local n = 0
for _ = 1, 20 do
  local back = json.decode(json.encode({ items = items }))
  n = n + #back.items
end
print(n)]] },
}

local scratch = path.join(fs.cwd(), ".zig-cache", "codemode_bench")
fs.remove_tree(scratch)
assert(fs.mkdir(path.join(scratch, "home")))
assert(fs.mkdir(path.join(scratch, "tmp")))
local env = { HOME = path.join(scratch, "home"), TMPDIR = path.join(scratch, "tmp") }

local function timed(argv)
  local t0 = time.clock()
  local r = proc.run(argv, { cwd = scratch, env = env, timeout = RUN_SECONDS_MAX })
  local ms = (time.clock() - t0) * 1000
  if not r.ok then return nil, (r.error or "failed") .. "\n" .. (r.stderr or "") end
  return ms, (r.stdout:gsub("%s+$", ""))
end

local function median(xs)
  local s = {}
  for i, v in ipairs(xs) do s[i] = v end
  table.sort(s)
  local n = #s
  if n % 2 == 1 then return s[(n + 1) // 2] end
  return (s[n // 2] + s[n // 2 + 1]) / 2
end

-- A fixed-seed generator, so a rerun gives the same interval for the same timings.
local seed = 12345
local function next_index(n)
  seed = (seed * 1103515245 + 12345) % 2147483648
  return seed % n + 1
end

-- The upper limit of the 95 % bootstrap interval of the median of xs.
local function upper_95(xs)
  local medians = {}
  for r = 1, RESAMPLES do
    local sample = {}
    for i = 1, #xs do sample[i] = xs[next_index(#xs)] end
    medians[r] = median(sample)
  end
  table.sort(medians)
  return medians[math.ceil(RESAMPLES * 0.975)]
end

local failures = 0
print(("codemode_bench: %d chunks, %d paired runs each"):format(#chunks, reps))
print(("%-9s %10s %10s %8s %9s %9s  %s"):format("chunk", "bin ms", "base ms", "speedup", "slow p50", "slow u95", "verdict"))
for _, c in ipairs(chunks) do
  local file = path.join(scratch, c.name .. ".lua")
  assert(fs.write(file, c.code .. "\n"))
  local a_ms, b_ms, slow = {}, {}, {}
  local problem
  for r = 1, reps do
    local a, b, a_out, b_out
    if r % 2 == 1 then
      a, a_out = timed({ bin, "script", file })
      b, b_out = timed({ base, "lua", file })
    else
      b, b_out = timed({ base, "lua", file })
      a, a_out = timed({ bin, "script", file })
    end
    if not a then problem = "bin failed: " .. a_out break end
    if not b then problem = "base failed: " .. b_out break end
    if a_out ~= b_out then problem = ("outputs differ: %q vs %q"):format(a_out, b_out) break end
    a_ms[r], b_ms[r], slow[r] = a, b, (a - b) / b
  end
  if problem then
    failures = failures + 1
    print(("%-9s FAIL %s"):format(c.name, problem))
  else
    local up = upper_95(slow)
    local verdict = "no measurable change"
    if up > SLOWDOWN_MAX then
      verdict = "REGRESSION"
      failures = failures + 1
    elseif up < 0 then
      verdict = "gain"
    end
    print(("%-9s %10.2f %10.2f %7.2fx %8.1f%% %8.1f%%  %s"):format(c.name, median(a_ms), median(b_ms),
      median(b_ms) / median(a_ms), median(slow) * 100, up * 100, verdict))
  end
end
fs.remove_tree(scratch)
print(("codemode_bench: %d failures"):format(failures))
os.exit(failures == 0 and 0 or 1)
