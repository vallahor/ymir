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
local row = "policy\tprobe\tfixed input\tno effect\tp.zig:probe\tverified\tfixture\n"
assert(fs.write(path.join(root, "p.zig"), '\ntest "probe" {}\n'))
assert(fs.write(ledger, header .. row))
local function status(summary, scope)
  assert(fs.write(log, summary .. "\n"))
  local r = proc.run({bin, "script", script, "--scope", scope, "--test-log", log},
    {cwd = root, timeout = 15})
  assert(r.started and not r.timed_out)
  return r.exit
end
local pass = "Build Summary: 2/2 steps succeeded; 4/4 tests passed"
assert(status(pass, "policy") == 0)
assert(status("Build Summary: 2/2 steps succeeded; 3/4 tests passed (1 skipped)", "policy") == 1)
assert(status("Build Summary: 2/2 steps succeeded; 0/0 tests passed", "policy") == 1)
assert(status(pass .. "\n" .. pass, "policy") == 1)
assert(status("Build Summary: 2/3 steps succeeded (1 failed); 4/4 tests passed", "policy") == 1)
assert(status(pass, "") == 2)
assert(fs.write(ledger, header .. row:gsub("probe\tverified", "absent\tverified")))
assert(status(pass, "policy") == 1)
fs.remove_tree(root)
print("parity gate: mapping, selection, skips, failures and complete run")
