-- proc.spawn: a program that runs beside the script, read line by line. arg[1] is the
-- ymir-server binary. Cleanup at the script's end with no process left is the Zig test
-- "script library: spawn reads long lines in parts and kills every live group at the end".
local bin = arg[1]
local function child(...) return { bin, "script", "spawn_child.lua", ... } end

-- a child that prints lines slowly, then ends with exit code 3
local h = assert(proc.spawn(child("lines", 3, 0.05, 3)))
print("pid", math.type(h.pid))
for _ = 1, 3 do print("read", h:read_line(10000)) end
print("end", h:read_line(10000))
print("wait", h:wait(10000))
print("stderr", (h:stderr():gsub("\n", "|")))

-- a timeout, then kill
local slow = assert(proc.spawn(child("lines", 1, 30)))
print("timeout", slow:read_line(50))
print("wait timeout", slow:wait(50))
print("kill", slow:kill())
print("killed read", slow:read_line(0))
print("killed wait", slow:wait(0))
print("kill again", slow:kill())

-- the env and cwd options
local e = assert(proc.spawn({ bin, "script", "script/stdin_env.lua" },
  { cwd = "..", env = { YMIR_SCRIPT_TEST = "set", YMIR_SCRIPT_N = 7 } }))
print("env", e:read_line(10000), e:read_line(10000), e:wait(10000))

-- nothing is lost: more lines than a handle holds, while another handle runs the loop
local bulk = assert(proc.spawn(child("bulk", 3000)))
local other = assert(proc.spawn(child("lines", 2, 0.2)))
print("other", other:read_line(10000), other:read_line(10000), other:read_line(10000), other:wait(10000))
local count, bad = 0, 0
for _ = 1, 4000 do
  local l = bulk:read_line(10000)
  if not l then break end
  count = count + 1
  if #l ~= 1000 or tonumber(l:sub(1, 4)) ~= count then bad = bad + 1 end
end
print("bulk", count, bad, bulk:wait(10000))

-- failures
print("missing", proc.spawn({ "ymir-no-such-program" }))
print("argv", pcall(proc.spawn, {}))

-- at most 8 live handles; the handles above were read to their end or killed
local live = {}
for i = 1, 8 do live[i] = assert(proc.spawn(child("lines", 1, 30))) end
print("ninth", pcall(proc.spawn, child("lines", 1, 30)))
live[1]:kill()
local again = assert(proc.spawn(child("lines", 1, 30)))
print("after kill", math.type(again.pid))

print("range", pcall(again.read_line, again, -1))
print("self", pcall(again.wait, "x", 0))
-- the 8 live handles are killed with their groups at the script's end
