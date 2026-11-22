-- The script library. arg[1] is the ymir-server binary (tools/conformance.lua passes it).
local bin = arg[1]
print("arg", arg[0])

-- proc.run: a program that ran, a program that failed, a program that did not start
local r = proc.run({ bin, "--version" })
print("version", r.started, r.ok, r.exit, r.stdout:match("^ymir%-server ") ~= nil,
  r.stdout:match("\nsqlite_version %d+%.%d+%.%d+\n") ~= nil)
r = proc.run({ bin, "script" })
print("usage", r.started, r.ok, r.exit, r.stderr:match("^usage:") ~= nil)
r = proc.run({ bin, "script", "exit_code.lua" })
print("exit", r.ok, r.exit, r.stdout)
r = proc.run({ "ymir-no-such-program" })
print("missing", r.started, r.ok, r.exit, type(r.error))
print("argv", pcall(proc.run, {}))
-- proc.run with stdin bytes and added environment variables
r = proc.run({ "sort" }, { stdin = "two\none\n" })
print("stdin", r.ok, (r.stdout:gsub("\r\n", "\n")))
r = proc.run({ bin, "script", "stdin_env.lua" }, { env = { YMIR_SCRIPT_TEST = "set", YMIR_SCRIPT_N = 7 } })
print("env", r.ok, r.stdout)
print("stdin max", pcall(proc.run, { bin }, { stdin = ("x"):rep(16 * 1024 + 1) }))
print("env name", pcall(proc.run, { bin }, { env = { ["A=B"] = "x" } }))

-- sqlite.read: rows and column names of one statement, read-only
local rows, cols = sqlite.read(":memory:", "SELECT 1 AS i, 2.5 AS f, 'a' AS t, NULL AS n")
print("sqlite", #rows, table.concat(cols, ","), rows[1][1], rows[1][2], rows[1][3], rows[1][4])
print("sqlite missing", sqlite.read("library_none.db", "SELECT 1"))
print("sqlite bad", select(2, sqlite.read(":memory:", "SELEC 1")))

-- path
print(path.join("a", "b/", "c.lua"), path.join("a", "/abs"), path.dir("a/b/c.lua"), path.dir("c.lua"))
print(path.base("a/b/c.lua"), path.base("a/b/"), path.ext("a/b/c.lua"), path.ext(".hidden"), path.ext("x"))

-- fs
local d = "library_tmp"
fs.remove_tree(d)
print("mkdir", fs.mkdir(path.join(d, "sub")), fs.is_dir(d), fs.exists(path.join(d, "none")))
print("write", fs.write(path.join(d, "b.txt"), "two\n"), fs.write(path.join(d, "a.txt"), "one"))
print("read", fs.read(path.join(d, "a.txt")), select(2, fs.read(path.join(d, "none"))))
print("list", table.concat(fs.list(d), ","))
print("copy", fs.copy(path.join(d, "a.txt"), path.join(d, "sub", "c.txt")), fs.read(path.join(d, "sub", "c.txt")))
print("copy missing", fs.copy(path.join(d, "none"), path.join(d, "x")))
print("sha256", fs.sha256(path.join(d, "a.txt")))
assert(fs.write(path.join(d, "empty"), ""))
print("sha256 empty", fs.sha256(path.join(d, "empty")))
print("sha256 missing", fs.sha256(path.join(d, "none")))
print("remove", fs.remove_tree(d), fs.exists(d))
print("cwd", fs.cwd():sub(1, 1) == "/" or fs.cwd():match("^%a:") ~= nil)

-- env and time
print("env", env.get("YMIR_NO_SUCH_VARIABLE"), os.getenv("YMIR_NO_SUCH_VARIABLE"))
local t0 = time.clock()
time.sleep(0.01)
print("time", time.clock() - t0 >= 0.005, time.now() > 1.7e9, math.type(os.time()))

-- json and re come with the base libraries
print(json.encode({ 1, 2 }), re.match("ab12", [[\d+]]))
