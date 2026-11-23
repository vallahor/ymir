-- A scoped inventory gate checks both the mappings and the supplied Zig test summary.
local bin = assert(arg[1])
local repo = path.join(fs.cwd(), "../../..")
local script = path.join(repo, "tools/parity_ledger.lua")
local root = path.join(repo, ".zig-cache/parity_gate")
local dir = path.join(root, "docs/parity")
assert(fs.mkdir(dir))
local header = "area\tid\tinput\tassertions\tzig_test\tstatus\tevidence\n"
local ledger = path.join(dir, "ledger.tsv")
local log = path.join(root, "result.log")
local row = "policy\tprobe\tfixed input\tno effect\tp.zig:probe\tverified\tee01888 result.log\n"
assert(fs.write(path.join(root, "p.zig"), '\ntest "probe" {}\n'))
assert(fs.write(ledger, header .. row))
local function status(summary, scope)
  assert(fs.write(log, summary .. "\n"))
  local r = proc.run({bin, "script", script, "--scope", scope, "--test-log", log},
    {cwd = root, timeout = 15})
  assert(r.started and not r.timed_out)
  return r.exit
end
local summary = "Build Summary: 2/2 steps succeeded; 4/4 tests passed"
local function named(module, name)
  return "1/2 root.test_0...OK\n2/2 " .. module .. ".test." .. name .. "...OK\nAll 2 tests passed."
end
local pass = named("p", "probe")
assert(status(pass, "policy") == 0)
local failures = {}
local function expect(label, want, got)
  if want ~= got then failures[#failures + 1] = label .. ": expected " .. want .. ", got " .. got end
end
assert(fs.write(ledger, header .. row:gsub("p.zig:probe", "p.zig:probe#absent")))
expect("case suffix", 1, status(pass, "policy"))
assert(fs.write(ledger, header .. row))
expect("different test", 1, status(named("p", "probe extended"), "policy"))
expect("different module", 1, status(named("other", "probe"), "policy"))
expect("truncated runner", 1, status("1/2 p.test.probe...OK", "policy"))
expect("skipped runner", 1, status("1/2 p.test.probe...OK\n2/2 p.test.other...SKIP\n1 passed; 1 skipped; 0 failed.", "policy"))
expect("summary only", 1, status(summary, "policy"))
assert(fs.write(ledger, header .. row:gsub("ee01888 ", "")))
expect("no commit", 1, status(pass, "policy"))
local quoted = 'probe "quoted" tail'
assert(fs.write(path.join(root, "p.zig"), [==[

test "probe \"quoted\" tail" {}
]==]))
assert(fs.write(ledger, header .. row:gsub("p.zig:probe", "p.zig:" .. quoted)))
expect("escaped quotes", 0, status(named("p", quoted), "policy"))
assert(fs.write(path.join(root, "p.zig"), '\ntest "probe" {}\n'))
assert(fs.write(ledger, header .. row))
assert(status("PASS\tp.zig:probe\nBuild Summary: 2/2 steps succeeded; 3/4 tests passed (1 skipped)", "policy") == 1)
assert(status("PASS\tp.zig:probe\nBuild Summary: 2/2 steps succeeded; 0/0 tests passed", "policy") == 1)
assert(status(pass .. "\n" .. pass, "policy") == 1)
assert(status("PASS\tp.zig:probe\nBuild Summary: 2/3 steps succeeded (1 failed); 4/4 tests passed", "policy") == 1)
assert(status(pass, "") == 2)
assert(fs.write(ledger, header .. row:gsub("probe\tverified", "absent\tverified")))
assert(status(pass, "policy") == 1)
fs.remove_tree(root)
assert(#failures == 0, table.concat(failures, "; "))
print("parity gate: mapping, selection, skips, failures and complete run")
