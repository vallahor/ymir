-- Regressions of the reference test gate (tools/reference_tests.lua) on a temporary git repo:
--
--   ymir-server script tools/reference_tests_test.lua BIN TOOLS_DIR [REFERENCE_REPO]
--
-- Supply absolute BIN and TOOLS_DIR. REFERENCE_REPO (default the gate's) must hold the pinned
-- revision: the marked test cites a real line, the bad reference cites a line past its end.
local bin, tools_dir = assert(arg[1]), assert(arg[2])
assert(bin:sub(1, 1) == "/" and tools_dir:sub(1, 1) == "/", "use absolute inputs")
local repo = arg[3] or "/Users/vallahor/projects/odin/ymir"
assert(fs.exists(repo), "no reference repo: " .. repo)
local root = assert(safe_root.new())

local function git(...)
  local argv = { "/usr/bin/git", "-c", "user.name=t", "-c", "user.email=t@t", "-c",
    "commit.gpgsign=false" }
  for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
  local r = proc.run(argv, { cwd = root, timeout = 30 })
  assert(r.exit == 0, "git " .. table.concat({ ... }, " ") .. ": " .. (r.stderr or ""))
end

local ZIG = table.concat({
  "const std = @import(\"std\");",
  "",
  "// reference: src/agent_core/prompt_test.odin:13",
  "test \"marked\" {",
  "    try std.testing.expect(true);",
  "}",
  "",
  "test \"unmarked\" {",
  "    try std.testing.expect(true);",
  "}",
  "",
  "test \"bad reference\" {",
  "    // reference: src/agent_core/prompt_test.odin:999999",
  "    try std.testing.expect(true);",
  "}",
  "",
}, "\n")

local ok, why = pcall(function()
  git("init", "-q", "--template=")
  assert(fs.mkdir(path.join(root, "server")))
  assert(fs.write(path.join(root, "server", "a.zig"), "const std = @import(\"std\");\n"))
  git("add", "-A")
  git("commit", "-q", "-m", "base")
  git("tag", "base")
  assert(fs.write(path.join(root, "server", "a.zig"), ZIG))
  git("add", "-A")
  git("commit", "-q", "-m", "tests")
  local r = proc.run({ bin, "script", path.join(tools_dir, "reference_tests.lua"), "base", repo },
    { cwd = root, timeout = 60 })
  local out = r.stdout or ""
  assert(r.exit == 1, "exit " .. tostring(r.exit) .. ": " .. out)
  assert(not out:find('test "marked"', 1, true), "the marked test is listed: " .. out)
  print("ok   a test with a valid reference line passes")
  assert(out:find('server/a.zig:8: test "unmarked": no reference line', 1, true),
    "the unmarked test is not listed: " .. out)
  print("ok   a test without a marker is listed")
  assert(out:find('server/a.zig:12: test "bad reference": bad reference ' ..
    'src/agent_core/prompt_test.odin:999999: the file has ', 1, true),
    "the bad reference is not listed: " .. out)
  print("ok   a reference past the end of the file is listed")
end)
assert(fs.remove_tree(root))
assert(ok, why)
print("reference_tests: 3 passed")
