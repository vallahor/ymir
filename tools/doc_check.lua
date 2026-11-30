-- The doc check: the public docs match the code they describe.
--
--   ymir-server script tools/doc_check.lua BIN [ZIG]
--
-- BIN is the ymir-server binary that runs the docs' Lua blocks. ZIG is the zig binary that builds
-- the C plugin example of docs/plugins.md; without it that build is skipped. Run it from the repository
-- root (`zig build doc_check` does). It fails when:
-- - a doc of the list below is missing, or misses a heading of its outline;
-- - a relative link or an anchor does not resolve;
-- - a code pointer (`path` or `path:symbol`, its first part a folder or file of the repository root)
--   names a file or symbol that does not exist;
-- - a code block marked to run (```lua run) fails: it runs with `ymir-server script`, with BIN as arg[1];
-- - the plugin example of docs/plugins.md (```c plugin and ```json plugin) differs from
--   examples/plugins/hello_c, does not build, or fails tools/plugin_check.lua;
-- - the wire schema has a method, an event or an error kind that docs/wire.md does not list;
-- - a doc uses a forbidden word (the list below);
-- - a cited test (`path` and the test name in quotes) does not exist.
-- It warns, and does not fail, on a TODO outside code blocks: a placeholder a maintainer must fill
-- before a release (the report channel of SECURITY.md).
-- Exit 0 when every check holds, 1 when one fails, 2 on a usage error.

local bin, zig = arg[1], arg[2]
if not bin then
  io.stderr:write("usage: ymir-server script tools/doc_check.lua BIN [ZIG]\n")
  os.exit(2)
end
if not (bin:sub(1, 1) == "/" or bin:sub(1, 1) == "\\" or bin:find("^%a:")) then
  bin = path.join(fs.cwd(), bin)
end

-- The docs and the headings of their outline. Each phase adds its docs here.
local docs = {
  {
    path = "docs/scripts.md",
    headings = { "The script entry", "The script library", "Exit codes", "Windows", "Project scripts" },
  },
  -- Its settings table is compared with the settings table by the test
  -- server/src/settings/doc.zig "settings doc: docs/configuration.md matches the table".
  { path = "docs/configuration.md", headings = { "Layers", "Settings" } },
  {
    path = "docs/providers.md",
    headings = {
      "The provider library", "Normalized types", "Wire adapters", "Descriptors", "Quirks",
      "Host transport", "Golden tests", "The fake provider", "Add an OpenAI-compatible provider",
    },
  },
  {
    path = "docs/wire.md",
    headings = {
      "Transport", "Framing", "Initialize", "Methods", "Events", "Errors", "Subscribe, replay and reconnect",
      "Requests to the user", "The x-ymir fields", "A minimal client", "The schema file and the wire id",
    },
  },
  -- The chapters written so far; later phases add theirs.
  {
    path = "docs/how-ymir-works.md",
    headings = { "1. Architecture", "2. Sessions and events", "3. The turn loop", "4. Codemode and search", "5. Payload and prompt cache", "6. Policy", "7. Workers and the planner", "8. Storage" },
  },
  {
    path = "docs/security.md",
    headings = { "Policy", "Rules", "Layers and the floor", "Modes", "Asks", "Scripts", "The audit log", "The policy block",
      "OS sandbox", "Network allowlist and proxy", "Workspace trust" },
  },
  { path = "docs/mcp.md", headings = { "Configuration", "Stdio servers", "HTTP servers", "Start and failures" } },
  {
    path = "docs/plugins.md",
    headings = { "What a plugin can add", "The C ABI", "Lua plugins", "Life cycle", "Policy", "Operations", "Provider",
      "Tool", "Context", "Command", "Limit", "A minimal example", "How to test", "Checklist before publishing" },
  },
  {
    path = "README.md",
    headings = { "What it is", "Install", "Quick start", "Providers", "Clients", "Configuration", "Security", "Extending",
      "Scripts and CI", "Privacy", "How it works", "Contributing", "Licence" },
  },
  {
    path = "docs/install.md",
    headings = { "Systems", "The release folder", "Verify the download", "Unsigned binaries", "Put it on PATH",
      "Build from source", "Updates", "Uninstall" },
  },
  {
    path = "docs/quickstart.md",
    headings = { "Build", "Start ymir-tui", "Choose a provider and a model", "A provider key", "The Claude subscription",
      "No model", "The keys", "The state and the log", "Stop the host" },
  },
  { path = "docs/gui.md", headings = { "Build", "Start the GUI", "Flags", "Checks with no display" } },
  {
    path = "docs/gui-parity.md",
    headings = { "User decisions (2026-11-22)", "1. Feature table", "2. Visual targets", "3. Slices",
      "4. Server gaps" },
  },
  { path = "docs/privacy.md", headings = { "What is stored where", "What leaves your machine", "How to delete it" } },
  { path = "CONTRIBUTING.md", headings = { "Before you start", "Build and test", "Rules", "Commits and pull requests", "Security problems" } },
  { path = "SECURITY.md", headings = { "Supported versions", "Report a problem", "What ymir protects", "What ymir does not protect" } },
  { path = "THIRD_PARTY.md", headings = { "Shipped in the binaries or beside them", "Used by the build only", "Flags" } },
  {
    path = "docs/nets.md",
    headings = { "What a net is", "When to use a net", "The Markdown format", "Refusals", "The Lua table form",
      "Semantics", "Handlers", "Limits", "Durability and recovery", "Concurrent edits", "The whole process",
      "Policy", "Examples" },
  },
  { path = "docs/nets/examples/pr-until-green.md", headings = { "Purpose", "Places", "Transitions", "Code" } },
  { path = "docs/nets/examples/lane-gate-merge.md", headings = { "Purpose", "Places", "Transitions", "Code" } },
  { path = "docs/nets/examples/bench-chain.md", headings = { "Purpose", "Places", "Transitions", "Code" } },
  { path = "docs/nets/examples/wait-ci-then-report.md", headings = { "Purpose", "Places", "Transitions", "Code" } },
  {
    path = "docs/nets/examples/review-fan-out-fan-in.md",
    headings = { "Purpose", "Places", "Transitions", "Code" },
  },
  { path = "docs/nets/examples/retry-with-backoff.md", headings = { "Purpose", "Places", "Transitions", "Code" } },
  {
    path = "docs/backlog.md",
    headings = { "User interface", "Server", "Release and platforms", "Tooling and housekeeping",
      "Validation that decides done" },
  },
}

-- Words the docs must not use: code is described in its own terms, never as derived from
-- another version or project (AGENTS.md). Compared in lower case.
local forbidden = {
  "translated from", "copied from", "ported from", "port of", "a port", "as in the old code",
  "same as before", "odin",
}

-- A Lua block that runs longer than this fails.
local run_seconds_max = 60
local scratch = path.join(".zig-cache", "doc_check")

local failures = 0
local function fail(doc, line, msg)
  failures = failures + 1
  print(("FAIL %s:%d: %s"):format(doc, line, msg))
end

local warnings = 0
local function warn(doc, line, msg)
  warnings = warnings + 1
  print(("WARN %s:%d: %s"):format(doc, line, msg))
end

local function read(p)
  local text, why = fs.read(p)
  if not text then return nil, why end
  return (text:gsub("\r\n", "\n"))
end

-- GitHub's anchor of a heading: lower case, punctuation dropped, spaces as "-".
local function slug(h)
  return (h:lower():gsub("[^%w%s_%-]", ""):gsub("%s", "-"))
end

-- The lines of text, with a flag for the lines inside fenced code blocks.
local function split(text)
  local lines, fenced, inside = {}, {}, false
  for l in (text .. "\n"):gmatch("(.-)\n") do
    local fence = l:match("^%s*```") ~= nil
    lines[#lines + 1] = l
    fenced[#lines] = inside or fence
    if fence then inside = not inside end
  end
  return lines, fenced
end

local anchors_of = {}
local function anchors(p)
  if anchors_of[p] then return anchors_of[p] end
  local set = {}
  local text = read(p)
  if text then
    local lines, fenced = split(text)
    for i, l in ipairs(lines) do
      local h = not fenced[i] and l:match("^#+%s+(.-)%s*$")
      if h then set[slug(h)] = true end
    end
  end
  anchors_of[p] = set
  return set
end

local function check_link(doc, n, target)
  if target:find("^%a[%w+.-]*:") then return end -- a URL
  local file, anchor = target:match("^([^#]*)#?(.*)$")
  local p = doc
  if file ~= "" then
    p = path.join(path.dir(doc), file)
    if not fs.exists(p) then return fail(doc, n, "the link target " .. target .. " does not exist") end
  end
  if anchor ~= "" and not anchors(p)[anchor] then
    fail(doc, n, "the anchor #" .. anchor .. " is not a heading of " .. p)
  end
end

local function word(text, name)
  return text:find("%f[%w_]" .. name:gsub("%p", "%%%0") .. "%f[^%w_]") ~= nil
end

local function check_pointer(doc, n, token)
  local file, symbol = token:match("^([%w_%./%-]+/[%w_%.%-]+%.%a+):?([%w_]*)$")
  -- a path whose first part is not in the repository root is an example (`DIR/settings.json`)
  if not file or not fs.exists(file:match("^[^/]+")) then return end
  local text = read(file)
  if not text then return fail(doc, n, "the code pointer " .. token .. " names no file") end
  if symbol ~= "" and not word(text, symbol) then
    fail(doc, n, "the code pointer " .. token .. ": " .. file .. " has no " .. symbol)
  end
end

local function check_test(doc, n, file, name)
  if not file:find("%.zig$") then return end
  local text = read(file)
  if not text then return fail(doc, n, "the cited test file " .. file .. " does not exist") end
  if not text:find('test "' .. name .. '"', 1, true) then
    fail(doc, n, file .. ' has no test "' .. name .. '"')
  end
end

local block_count = 0
local function run_block(doc, n, code)
  block_count = block_count + 1
  fs.mkdir(scratch)
  local file = path.join(scratch, ("block_%d.lua"):format(block_count))
  local ok, why = fs.write(file, code)
  if not ok then return fail(doc, n, why) end
  local r = proc.run({ bin, "script", file, bin }, { timeout = run_seconds_max })
  if not r.ok then
    fail(doc, n, "the Lua block fails: " .. (r.error or "") .. "\n" .. r.stdout .. r.stderr)
  end
end

-- The plugin example blocks: each must equal its file in examples/plugins/hello_c.
local plugin_blocks = {}
local plugin_files = { c = "examples/plugins/hello_c/plugin.c", json = "examples/plugins/hello_c/plugin.json" }

local function plugin_block(doc, n, language, code)
  local file = plugin_files[language]
  if not file then return fail(doc, n, "a plugin block is c or json, not " .. language) end
  if read(file) ~= code then return fail(doc, n, "the " .. language .. " plugin block differs from " .. file) end
  plugin_blocks[language] = { doc = doc, line = n, code = code }
end

-- Builds the C example with ZIG and runs the plugin check on it. Packages do not load on
-- Windows yet, so the run there stops after the comparison.
local function check_plugin_example()
  local c, manifest = plugin_blocks.c, plugin_blocks.json
  if not c and not manifest then return end
  if not c or not manifest then return fail("docs/plugins.md", 0, "the plugin example needs a c and a json block") end
  if not zig or path.sep == "\\" then return end
  local dir = path.join(scratch, "hello_c")
  assert(fs.mkdir(dir))
  assert(fs.write(path.join(dir, "plugin.c"), c.code))
  assert(fs.write(path.join(dir, "plugin.json"), manifest.code))
  local built = proc.run({ zig, "cc", "-shared", "-fPIC", "-std=c11", "-I", "sdk/plugin", "-o", path.join(dir, "plugin.so"),
    path.join(dir, "plugin.c") }, { timeout = 300 })
  if not built.ok then return fail(c.doc, c.line, "the C plugin does not build: " .. (built.error or "") .. built.stderr) end
  local r = proc.run({ bin, "script", "tools/plugin_check.lua", bin, dir, "--call", "tool.greet", "--input", '{"name":"Ada"}' },
    { timeout = run_seconds_max })
  if not r.ok then fail(c.doc, c.line, "the C plugin fails the plugin check:\n" .. r.stdout .. r.stderr) end
end

local function check_doc(d)
  local text, why = read(d.path)
  if not text then return fail(d.path, 0, "the doc is missing: " .. why) end
  local lines, fenced = split(text)
  local have = {}
  local block, block_line, block_language = nil, 0, nil
  for n, l in ipairs(lines) do
    local low = l:lower()
    for _, w in ipairs(forbidden) do
      if low:find("%f[%w]" .. w:gsub("%p", "%%%0") .. "%f[^%w]") then
        fail(d.path, n, 'the forbidden word "' .. w .. '"')
      end
    end
    if block then
      if l:match("^%s*```") then
        local code = table.concat(block, "\n") .. "\n"
        if block_language then plugin_block(d.path, block_line, block_language, code) else run_block(d.path, block_line, code) end
        block, block_language = nil, nil
      else
        block[#block + 1] = l
      end
    elseif l:match("^%s*```lua run%s*$") then
      block, block_line = {}, n
    elseif l:match("^%s*```(%a+) plugin%s*$") then
      block, block_line, block_language = {}, n, l:match("^%s*```(%a+) plugin%s*$")
    elseif not fenced[n] then
      if l:find("%f[%w]TODO%f[^%w]") then warn(d.path, n, "an open placeholder: " .. l:gsub("^%s+", "")) end
      local h = l:match("^#+%s+(.-)%s*$")
      if h then have[h] = true end
      for target in l:gmatch("%]%(([^%)%s]+)%)") do check_link(d.path, n, target) end
      for token in l:gmatch("`([^`]+)`") do check_pointer(d.path, n, token) end
      for file, name in l:gmatch('`([^`]+)`%s+"([^"]+)"') do check_test(d.path, n, file, name) end
    end
  end
  if block then fail(d.path, block_line, "the code block has no end") end
  for _, h in ipairs(d.headings) do
    if not have[h] then fail(d.path, 0, 'the heading "' .. h .. '" is missing') end
  end
end

-- Every method, event and error kind of the wire schema is listed in docs/wire.md as `name`.
local function check_schema()
  local doc = "docs/wire.md"
  local text = read(doc)
  local schema_text = read("docs/api/schema-v1.json")
  if not text or not schema_text then return end
  local schema = json.decode(schema_text)
  for _, group in ipairs({ "x-methods", "x-events", "x-errors" }) do
    local names = {}
    for name in pairs(schema[group] or {}) do names[#names + 1] = name end
    table.sort(names)
    if #names == 0 then fail(doc, 0, "the wire schema has no " .. group) end
    for _, name in ipairs(names) do
      if not text:find("`" .. name .. "`", 1, true) then
        fail(doc, 0, "the wire schema's " .. group .. " entry " .. name .. " is not listed")
      end
    end
  end
end

for _, d in ipairs(docs) do check_doc(d) end
check_schema()
check_plugin_example()
fs.remove_tree(scratch)
print(("doc_check: %d docs, %d Lua blocks, %d failures, %d warnings"):format(#docs, block_count, failures, warnings))
os.exit(failures == 0 and 0 or 1)
