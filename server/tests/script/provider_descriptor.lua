-- A provider added from docs/providers.md alone: the descriptor example of the doc passes
-- `ymir-server provider-check` against the fake provider.
local bin = arg[1]
local doc = assert(fs.read("../../../docs/providers.md"))
local json = doc:match("<!%-%- descriptor example %-%->%s*```json\n(.-)```")
assert(json, "docs/providers.md has no descriptor example")
local dir = "../../../.zig-cache/provider_check"
fs.mkdir(dir)
local file = path.join(dir, "descriptor.json")
assert(fs.write(file, json))
local r = proc.run({ bin, "provider-check", file, "--model", "some-model" })
fs.remove_tree(dir)
io.write(r.stdout, r.stderr)
os.exit(r.exit)
