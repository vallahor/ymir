-- The Zig server arm of the bench runner: one BENCH_BUILD dir with an app build and this server.
--
--   ymir-server script tools/bench_arm.lua APP_TREE DIR
--   ymir-server script tools/bench_arm.lua --clean DIR
--
-- APP_TREE is a git checkout of the app with a finished build: build/ymir and build/ymir.server-build. The script
-- builds this server (`zig build -j1 -Doptimize=ReleaseFast -Dbuild_id=ID`) with ID, the first field of
-- build/ymir.server-build, so
-- the app takes it as its own server. It makes DIR (it must not exist):
--   DIR/.git                     a shared clone of APP_TREE with HEAD at its commit (no files checked out)
--   DIR/.bench-arm               the marker: --clean removes only a dir that has it
--   DIR/build/ymir               the app
--   DIR/build/ymir.server-build  the app's server build record
--   DIR/build/ymir-server        this server, built with ID
--   DIR/build/libfff_c.dylib     when APP_TREE has it
-- and prints DIR. The bench runner takes it as BENCH_BUILD=DIR (with COMMIT, the commit of APP_TREE). The app then
-- links its sessions to DIR/build/ymir-server. The runner's CTX_AT reaches this server through the env: a main session
-- folds past CTX_AT tokens, over the `context` setting's `at`. --clean DIR removes such a dir. Env ZIG: the zig binary (default:
-- zig on PATH). Exit 0 on success, 1 on a failure, 2 on a usage error.

local BUILD_SECONDS_MAX = 3600
local GIT_SECONDS_MAX = 300
-- The file that marks a dir this script made, and its text.
local MARKER = ".bench-arm"
local MARKER_TEXT = "made by tools/bench_arm.lua\n"
local COPY_SECONDS_MAX = 300

local function fail(code, text)
  io.stderr:write("bench_arm: " .. text .. "\n")
  os.exit(code)
end

local function absolute(p)
  if p:sub(1, 1) == "/" then return p end
  return path.join(fs.cwd(), p)
end

-- Runs argv; its stdout, or a failure that names the command and its stderr.
local function run(argv, options)
  local r = proc.run(argv, options)
  if not r.ok then
    fail(1, table.concat(argv, " ") .. ": " .. tostring(r.error) .. "\n" .. tostring(r.stderr))
  end
  return r.stdout
end

local USAGE = "usage: ymir-server script tools/bench_arm.lua APP_TREE DIR | --clean DIR"
if path.sep == "\\" then fail(2, "the bench runner does not run on Windows") end

if arg[1] == "--clean" then
  if not arg[2] or arg[3] then fail(2, USAGE) end
  local dir = absolute(arg[2])
  if not fs.exists(dir) then
    print("nothing at " .. dir)
    os.exit(0)
  end
  -- Only a dir this script made: never an arbitrary folder.
  if fs.read(path.join(dir, MARKER)) ~= MARKER_TEXT then
    fail(1, dir .. " is not a bench arm dir (no " .. MARKER .. " that this script wrote)")
  end
  local ok, why = fs.remove_tree(dir)
  if not ok then fail(1, why) end
  print("removed " .. dir)
  os.exit(0)
end

if not arg[1] or not arg[2] or arg[3] then fail(2, USAGE) end
local app = absolute(arg[1])
local dir = absolute(arg[2])
local zig = env.get("ZIG") or "zig"
-- This repo: the script is tools/bench_arm.lua.
local repo = path.dir(path.dir(absolute(arg[0])))
if not fs.exists(path.join(repo, "build.zig")) then fail(1, "no build.zig in " .. repo) end
if fs.exists(dir) then fail(1, dir .. " exists") end

local record = fs.read(path.join(app, "build", "ymir.server-build"))
if not record then fail(1, "no build/ymir.server-build in " .. app) end
local id = record:match("^(%x+)%s")
if not id or #id ~= 64 then fail(1, "the first field of build/ymir.server-build is not a 64-digit build id") end
if not fs.exists(path.join(app, "build", "ymir")) then fail(1, "no build/ymir in " .. app) end
local commit = run({ "git", "-C", app, "rev-parse", "--verify", "HEAD^{commit}" }, { timeout = GIT_SECONDS_MAX }):match("%x+")

-- The server first: a failed build leaves no dir.
run({ zig, "build", "-j1", "-Doptimize=ReleaseFast", "-Dbuild_id=" .. id }, { cwd = repo, timeout = BUILD_SECONDS_MAX })
local server = path.join(repo, "zig-out", "bin", "ymir-server")
local version = run({ server, "--version" }, { timeout = 30 })
if not version:find(id, 1, true) then fail(1, "the server reports another build id: " .. version) end

run({ "git", "clone", "-q", "--shared", "--no-checkout", app, dir }, { timeout = GIT_SECONDS_MAX })
-- The marker first: --clean can remove a dir that a later step left half made.
local ok, why = fs.write(path.join(dir, MARKER), MARKER_TEXT)
if not ok then fail(1, why) end
-- HEAD at the commit with no checkout: the runner checks HEAD only, and the files are not needed.
run({ "git", "-C", dir, "update-ref", "--no-deref", "HEAD", commit }, { timeout = GIT_SECONDS_MAX })
local build = path.join(dir, "build")
ok, why = fs.mkdir(build)
if not ok then fail(1, why) end
local files = { path.join(app, "build", "ymir"), path.join(app, "build", "ymir.server-build"), server }
local fff = path.join(app, "build", "libfff_c.dylib")
if fs.exists(fff) then files[#files + 1] = fff end
for _, file in ipairs(files) do run({ "cp", "-p", file, build }, { timeout = COPY_SECONDS_MAX }) end
local head = run({ "git", "-C", dir, "rev-parse", "HEAD" }, { timeout = GIT_SECONDS_MAX }):match("%x+")
if head ~= commit then fail(1, dir .. " HEAD is " .. tostring(head) .. ", not " .. commit) end
print(dir)
