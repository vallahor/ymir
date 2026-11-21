-- The plugin check a plugin author runs before publishing (docs/plugins.md, "How to test"):
--
--   ymir-server script tools/plugin_check.lua BIN DIR [--config JSON] [--call OPERATION [--input JSON] [--repeat N]]
--
-- It runs `BIN plugin-check` on the package in DIR. The server loads the package as it does at a
-- reload, checks that a native entry returns NULL for another ABI major, registers the plugin,
-- publishes its descriptors beside the built-in providers and makes the one call asked for. The
-- result of that call must be JSON text. Exit 0 when the plugin passes, 1 when it fails, 2 on a
-- usage error.

local usage = "usage: ymir-server script tools/plugin_check.lua BIN DIR [--config JSON] [--call OPERATION [--input JSON] [--repeat N]]\n"
local bin, dir = arg[1], arg[2]
if not bin or not dir then
  io.stderr:write(usage)
  os.exit(2)
end

local argv = { bin, "plugin-check", dir }
local operation
for i = 3, #arg do
  argv[#argv + 1] = arg[i]
  if arg[i - 1] == "--call" then operation = arg[i] end
end

local r = proc.run(argv, { timeout = 60 })
io.write(r.stdout or "")
io.stderr:write(r.stderr or "")
if not r.started then
  io.stderr:write("plugin_check: " .. tostring(r.error) .. "\n")
  os.exit(1)
end
if r.exit == 2 then os.exit(2) end
if not r.ok then
  print("plugin_check: fail")
  os.exit(1)
end
if operation then
  local result = r.stdout:match("\ncall " .. operation:gsub("%p", "%%%0") .. ": (.-)\n")
  if not result or not pcall(json.decode, result) then
    print("plugin_check: the result of " .. operation .. " is not JSON text")
    os.exit(1)
  end
end
print("plugin_check: pass")
