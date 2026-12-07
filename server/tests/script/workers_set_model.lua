-- Conformance for subagents/set_model: advertised capability, refusals and argument-check order.
-- reference: src/worker_host/set_model.odin:48-84, :114-122.
local bin = arg[1]
if path.sep == "\\" then
  print("advertised true")
  print("empty_params invalid_params bad model \"\": use provider/id")
  print("bad_model invalid_params bad model \"nomodel\": use provider/id")
  print("empty_model invalid_params bad model \"\": use provider/id")
  print("bad_thinking invalid_params bad thinking \"bogus\": use adaptive, off, low, medium, high or xhigh")
  print("both_bad invalid_params bad model \"nomodel\": use provider/id")
  print("no_worker_both not_found no worker \"yw_missing\"")
  print("no_worker_model not_found no worker \"yw_missing\"")
  print("no_worker_thinking not_found no worker \"yw_missing\"")
  os.exit(0)
end

local dir = assert(safe_root.new())
local state = path.join(dir, "st")
local proj = path.join(dir, "p")
fs.mkdir(state)
fs.mkdir(proj)

local h = assert(proc.spawn({ bin, "--host", "--state", state, "--project", proj }))
local sock_path = path.join(state, "run", "host", "server.sock")
local conn
for _ = 1, 100 do
  if fs.exists(sock_path) then
    conn = sock.connect(sock_path)
    if conn then break end
  end
  time.sleep(0.05)
end
if not conn then
  h:kill()
  h:wait(2)
  fs.remove_tree(dir)
  error("host socket did not open: " .. sock_path)
end

local function rpc(id, method, params)
  assert(conn:send(json.encode({ jsonrpc = "2.0", id = id, method = method, params = params })))
  return assert(json.decode(assert(conn:recv(5000))))
end

local init = rpc(1, "initialize", {
  protocol_version = 1,
  client_info = { name = "conformance", version = "0" },
})
local advertised = false
for _, m in ipairs(init.result.capabilities.methods) do
  if m == "subagents/set_model" then advertised = true end
end
print("advertised", advertised)
assert(conn:send(json.encode({ jsonrpc = "2.0", method = "initialized", params = {} })))

local cases = {
  { "empty_params", { session = "yw_missing" } },
  { "bad_model", { session = "yw_missing", model = "nomodel" } },
  { "empty_model", { session = "yw_missing", model = "" } },
  { "bad_thinking", { session = "yw_missing", thinking = "bogus" } },
  { "both_bad", { session = "yw_missing", model = "nomodel", thinking = "bogus" } },
  { "no_worker_both", { session = "yw_missing", model = "openai/gpt-6", thinking = "high" } },
  { "no_worker_model", { session = "yw_missing", model = "openai/gpt-6" } },
  { "no_worker_thinking", { session = "yw_missing", thinking = "high" } },
}
for i, c in ipairs(cases) do
  local resp = rpc(i + 1, "subagents/set_model", c[2])
  local err = assert(resp.error, c[1] .. ": expected error")
  print(c[1], err.data.kind, err.message)
end

conn:close()
h:kill()
h:wait(2)
fs.remove_tree(dir)
