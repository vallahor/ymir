-- The fixtures of the GUI's headless scripts: the host's state a script starts from.
--
-- Usage: ymir-server script tools/headless_fixture.lua --list
--        ymir-server script tools/headless_fixture.lua SCRIPT BASE
--
-- --list prints the names of the scripts that have a fixture, one per line. SCRIPT BASE builds
-- the fixture of script SCRIPT in the empty folder BASE:
-- - BASE/launch: the folder the app starts in (its project), with the files and the git
--   repositories the fixture names (git through proc.run);
-- - BASE/fixture.jsonl: the host's sessions as the wire lines a host sends (`ymir --headless
--   SCRIPT --fixture FILE`): each session's history as its durable events, its title as a
--   `session.updated`. The sessions come in the order of their creation, so that the newest
--   is listed first;
-- - on the standard output: the app's other arguments, one per line (`--session ID` opens a
--   session of the launch folder at the start).
-- - BASE/github (when present): the saved API replies for that case.
-- One builder serves each shared fixture; USES names the scripts of each builder.

local LOCAL = { id = "local", name = "", via = "local" }
local GIT_IDENTITY = { "-c", "user.email=headless@ymir.invalid", "-c", "user.name=ymir headless" }
local SESSIONS_MAX = 64

local function die(message)
  io.stderr:write("headless_fixture: " .. message .. "\n")
  os.exit(1)
end

-- Days from 1970-01-01 to the civil date y-m-d (the proleptic Gregorian calendar).
local function days_of(y, m, d)
  if m <= 2 then y = y - 1 end
  local era = math.floor(y / 400)
  local year_of_era = y - era * 400
  local month = m > 2 and m - 3 or m + 9
  local day_of_year = math.floor((153 * month + 2) / 5) + d - 1
  local day_of_era = year_of_era * 365 + math.floor(year_of_era / 4)
    - math.floor(year_of_era / 100) + day_of_year
  return era * 146097 + day_of_era - 719468
end

-- The civil date of a day count from 1970-01-01.
local function civil_of(days)
  days = days + 719468
  local era = math.floor(days / 146097)
  local day_of_era = days - era * 146097
  local year_of_era = math.floor((day_of_era - math.floor(day_of_era / 1460)
    + math.floor(day_of_era / 36524) - math.floor(day_of_era / 146096)) / 365)
  local day_of_year = day_of_era - (365 * year_of_era + math.floor(year_of_era / 4)
    - math.floor(year_of_era / 100))
  local month = math.floor((5 * day_of_year + 2) / 153)
  local d = day_of_year - math.floor((153 * month + 2) / 5) + 1
  local m = month < 10 and month + 3 or month - 9
  local y = year_of_era + era * 400
  if m <= 2 then y = y + 1 end
  return y, m, d
end

-- Unix ms of an ISO time (2026-01-01T10:00:00.000Z) or of a number of ms.
local function ms_of(created)
  if tostring(created):match("^%d+$") then return math.tointeger(tonumber(created)) end
  local y, mo, d, h, mi, s, ms = tostring(created):match(
    "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)%.(%d+)Z$")
  if not y then die("not an ISO time: " .. tostring(created)) end
  local days = days_of(tonumber(y), tonumber(mo), tonumber(d))
  return math.tointeger(((days * 24 + tonumber(h)) * 60 + tonumber(mi)) * 60000
    + tonumber(s) * 1000 + tonumber(ms))
end

local function iso_of(ms)
  local days = math.floor(ms / 86400000)
  local rest = ms - days * 86400000
  local y, m, d = civil_of(days)
  return ("%04d-%02d-%02dT%02d:%02d:%02d.%03dZ"):format(y, m, d, math.floor(rest / 3600000),
    math.floor(rest / 60000) % 60, math.floor(rest / 1000) % 60, rest % 1000)
end

-- One build: its folder, its sessions and the app's arguments.
local function new_fixture(base)
  return { base = base, sessions = {}, args = {} }
end

-- A durable event of session s, its seq the next one and its time one ms after the last.
local function event(s, kind, turn, item, author, data)
  s.seq = s.seq + 1
  local params = { seq = s.seq, session = s.id, type = kind, at = iso_of(s.created + s.seq),
    data = data }
  params.turn = turn
  params.item = item
  params.author = author
  s.lines[#s.lines + 1] = json.encode({ jsonrpc = "2.0", method = "event", params = params })
end

local function turn_end(s)
  if not s.turn then return end
  event(s, "turn.completed", s.turn, nil, nil, { status = "completed",
    usage = { input = 0, output = 0, cache_read = 0, cache_write = 0, cost = 0 } })
  s.turn = nil
end

-- An item of KIND with its data; a user_message starts a turn (the open one completes first).
local function item(s, kind, status, data)
  s.items = s.items + 1
  local id = "it_" .. s.items
  local author = nil
  if kind == "user_message" then
    turn_end(s)
    s.turns = s.turns + 1
    s.turn = "t_" .. s.turns
    event(s, "turn.started", s.turn, nil, LOCAL, { id = s.turn, started_seq = s.seq + 1,
      status = "running", input_item = id, author = LOCAL,
      started_at = iso_of(s.created + s.seq + 1) })
    author = LOCAL
  end
  local whole = { id = id, turn = s.turn, kind = kind, author = author, status = status,
    at = iso_of(s.created + s.seq + 1), data = data }
  event(s, "item.completed", s.turn, id, author, whole)
end

local function decode(text)
  local ok, value = pcall(json.decode, text)
  if not ok then die("not JSON: " .. text) end
  return value
end

-- session(fx, ID, CREATED, words): one session of the host. CREATED is an ISO time or unix ms;
-- each event is one ms later. The words, in order:
--   user TEXT          a user_message that starts a turn
--   agent TEXT         an agent_message in the open turn
--   item KIND DATA     an item of KIND with DATA (its data object, JSON)
--   failed KIND DATA   the same, status failed
--   title TEXT         a session.updated with the title
--   setting KEY JSON   a settings.updated of the session
-- A session with no title takes its first prompt as its title.
local function session(fx, id, created, words)
  if #fx.sessions >= SESSIONS_MAX then die("more than " .. SESSIONS_MAX .. " sessions") end
  local s = { id = id, created = ms_of(created), order = #fx.sessions, lines = {}, seq = 0,
    items = 0, turns = 0, rev = 0 }
  local first, titled = nil, false
  local i = 1
  while i <= #words do
    local op, a, b = words[i], words[i + 1], words[i + 2]
    if a == nil then die(id .. ": " .. tostring(op) .. " lacks its arguments") end
    if op == "user" then
      first = first or a
      item(s, "user_message", "completed", { text = a, mode = "queue", client = "fixture" })
      i = i + 2
    elseif op == "agent" then
      item(s, "agent_message", "completed", { text = a })
      i = i + 2
    elseif op == "item" or op == "failed" then
      if b == nil then die(id .. ": " .. op .. " lacks its data") end
      local data = decode(b)
      if a == "user_message" then first = first or data.text end
      item(s, a, op == "item" and "completed" or "failed", data)
      i = i + 3
    elseif op == "title" then
      titled = true
      event(s, "session.updated", nil, nil, nil, { title = a })
      i = i + 2
    elseif op == "setting" then
      if b == nil then die(id .. ": setting lacks its value") end
      s.rev = s.rev + 1
      event(s, "settings.updated", nil, nil, nil, { scope = "session", key = a,
        value = decode(b), rev = s.rev })
      i = i + 3
    else
      die(id .. ": unknown word " .. tostring(op))
    end
  end
  turn_end(s)
  if not titled and first then event(s, "session.updated", nil, nil, nil, { title = first }) end
  fx.sessions[#fx.sessions + 1] = s
end

local function mkdir(fx, relative)
  local full = path.join(fx.base, relative)
  local ok, err = fs.mkdir(full)
  if not ok then die(tostring(err)) end
  return full
end

local function write(fx, relative, text)
  local full = path.join(fx.base, relative)
  mkdir(fx, path.dir(relative))
  local ok, err = fs.write(full, text)
  if not ok then die(tostring(err)) end
end

-- git ARGS in the folder dir of the fixture, with a fixed identity.
local function git(fx, dir, args)
  local project = path.join(fx.base, dir)
  assert(safe_root.check(fx.base, args[1] ~= "init" and project or nil,
    project, fx.home, fx.tmp))
  local argv = { "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM=1",
    "HOME=" .. fx.home, "TMPDIR=" .. fx.tmp, "/usr/bin/git" }
  for _, a in ipairs(GIT_IDENTITY) do argv[#argv + 1] = a end
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local r = proc.run(argv, { cwd = project, timeout = 60 })
  if not r.ok then
    die("git " .. table.concat(args, " ") .. ": " .. tostring(r.error) .. " " .. tostring(r.stderr))
  end
  assert(not r.truncated)
  return r.stdout
end

-- A git repository in dir on branch main, with one commit of the files (name -> text).
local function repo(fx, dir, files)
  assert(safe_root.check(fx.base, nil, path.join(fx.base, dir)))
  mkdir(fx, dir)
  git(fx, dir, { "init", "-q", "--template=", "-b", "main" })
  local names = {}
  for name in pairs(files) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do write(fx, path.join(dir, name), files[name]) end
  git(fx, dir, { "add", "." })
  git(fx, dir, { "commit", "-qm", "first commit" })
end

-- The builders, by the shared fixture they make.
local builders = {}

-- Projects projA (alpha one, two, three), projB (beta one) and the folder scratch (scratch one);
-- the launch folder has no session.
function builders.sidebar_dots(fx)
  for _, dir in ipairs({ "projA", "projB", "scratch" }) do mkdir(fx, dir) end
  session(fx, "aaa", "2026-01-01T10:00:00.000Z", { "user", "alpha one" })
  session(fx, "aab", "2026-01-02T10:00:00.000Z", { "user", "alpha two" })
  session(fx, "aac", "2025-12-31T10:00:00.000Z", { "user", "alpha three" })
  session(fx, "bbb", "2026-01-03T10:00:00.000Z", { "user", "beta one" })
  session(fx, "ccc", "2026-01-04T10:00:00.000Z", { "user", "scratch one" })
end

-- Keep the owner in the second sidebar row, where the menu scripts right-click it.
function builders.worker_menu(fx)
  session(fx, "aaa", "2026-01-01T10:00:00.000Z", { "user", "alpha one" })
  session(fx, "aab", "2026-01-02T10:00:00.000Z", { "user", "alpha two" })
  event(fx.sessions[1], "worker.updated", nil, nil, nil,
    { session = "yw_menu_1", state = "running" })
end

-- Projects projA (alpha one, two) and projB (beta one); the launch folder has no session.
function builders.sidebar_menus(fx)
  for _, dir in ipairs({ "projA", "projB" }) do mkdir(fx, dir) end
  session(fx, "aaa", "2026-01-01T10:00:00.000Z", { "user", "alpha one" })
  session(fx, "aab", "2026-01-02T10:00:00.000Z", { "user", "alpha two" })
  session(fx, "bbb", "2026-01-03T10:00:00.000Z", { "user", "beta one" })
  -- Each fixture session has its own transcript as well as the launch index.
  for _, s in ipairs(fx.sessions) do
    write(fx, "sessions/" .. s.id .. ".jsonl", table.concat(s.lines, "\n") .. "\n")
  end
end

-- One session of the launch folder, open at the start: a prompt and its answer.
function builders.btw(fx)
  session(fx, "main", "2026-01-01T10:00:00.000Z",
    { "user", "refactor the parser", "agent", "Parser refactored." })
  fx.args = { "--session", "main" }
end

-- A git project proj with two sessions whose histories are taller than the view: "alpha one"
-- (replies a-01 to a-40) and "beta one" (b-01 to b-40).
function builders.view_keep(fx)
  repo(fx, "proj", { ["f.txt"] = "one\n" })
  local function long(id, first, prefix)
    local words = { "user", first }
    for i = 1, 40 do
      local n = ("%02d"):format(i)
      for _, w in ipairs({ "user", "next " .. n, "agent", prefix .. "-" .. n .. " done." }) do
        words[#words + 1] = w
      end
    end
    session(fx, id, "2026-01-01T10:00:00.000Z", words)
  end
  long("aaa", "alpha one", "a")
  long("bbb", "beta one", "b")
end

-- Project projA with 10 sessions: "topic N", answered "answer N".
function builders.memory_release(fx)
  mkdir(fx, "projA")
  for i = 0, 9 do
    session(fx, "s" .. i, ("2026-01-1%dT10:00:00.000Z"):format(i),
      { "user", "topic " .. i, "agent", "answer " .. i })
  end
end

-- Git projects projA (alpha one; a01.txt to a30.txt changed) and projB (beta one; b.txt changed).
function builders.panel_keep(fx)
  local a = {}
  for i = 1, 30 do a[("a%02d.txt"):format(i)] = "one\n" end
  repo(fx, "projA", a)
  repo(fx, "projB", { ["b.txt"] = "one\n" })
  for name in pairs(a) do write(fx, path.join("projA", name), "one\ntwo\nthree\n") end
  write(fx, "projB/b.txt", "one\ntwo\nthree\n")
  session(fx, "aaa", "2026-01-01T10:00:00.000Z", { "user", "alpha one" })
  session(fx, "bbb", "2026-01-03T10:00:00.000Z", { "user", "beta one" })
end

-- One long session of the launch folder, open at the start: 120 turns of a prompt, a reply, a
-- bash call and a long answer between two markers (MKnnnK, ZEnnnZ).
function builders.perf_resize(fx)
  local words_text = "the painter repaints dirty tiles while the shader evaluates signed "
    .. "distances for every pixel of each quad and"
  local words = {}
  for i = 0, 119 do
    local n = ("%03d"):format(i)
    local long = "MK" .. n .. "K" .. (" " .. words_text):rep(8) .. " ZE" .. n .. "Z."
    for _, w in ipairs({ "user", "question " .. n, "agent", "Looking.", "item", "tool_call",
      [[{"tool":"bash","args":{"command":"ls"},"output":"a.txt"}]], "agent", long }) do
      words[#words + 1] = w
    end
  end
  session(fx, "perf", "2026-01-01T10:00:00.000Z", words)
  fx.args = { "--session", "perf" }
end

-- One long session of the launch folder, open at the start: 300 turns of a prompt (PQnnnQ),
-- three bash calls and a short answer (ANnnnA).
function builders.rail_long(fx)
  local words = {}
  for i = 0, 299 do
    local n = ("%03d"):format(i)
    words[#words + 1] = "user"
    words[#words + 1] = "PQ" .. n .. "Q run the checks"
    for t = 1, 3 do
      words[#words + 1] = "item"
      words[#words + 1] = "tool_call"
      words[#words + 1] = ([[{"tool":"bash","args":{"command":"make check%d"},"output":"ok"}]])
        :format(t)
    end
    words[#words + 1] = "agent"
    words[#words + 1] = "AN" .. n .. "A all green."
  end
  session(fx, "rail", "2026-01-01T10:00:00.000Z", words)
  fx.args = { "--session", "rail" }
end

-- The launch folder with no session and one session in the folder loose (loose one).
function builders.sidebar_fold_height(fx)
  mkdir(fx, "loose")
  session(fx, "lll", "2026-01-01T10:00:00.000Z", { "user", "loose one" })
end

-- Two Lua files in the launch folder for @file:symbol mentions.
function builders.mention_nav(fx)
  write(fx, "launch/nav.lua", "-- comment\nfunction first_target() end\n\n"
    .. "function second_target() end\nfunction second_guess() end\n")
  write(fx, "launch/other.lua", "function same_target() end\n")
end

-- The files of mention_symbols.txt: Lua and other sources for @path:symbol completion, a
-- quoted path with a space, nested and non-ASCII folders, and files with no outline.
function builders.mention_symbols(fx)
  write(fx, "launch/symbols.lua", "-- function fake_comment() end\n"
    .. "function actual_name(value) return value end\n"
    .. "function other_name() return 1 end\n"
    .. "function ask_refs_parse() end\n"
    .. "function ask_parse_num() end\n"
    .. "function ask_parse() end\n")
  write(fx, "launch/quoted symbols.lua", "function quoted_name() return 2 end\n")
  write(fx, "launch/src/agent/ask.odin", "package fixture\nask_parse :: proc() {}\n")
  write(fx, "launch/no_outline.xyz", "fake_name :: proc() {}\n")
  write(fx, "launch/scoped/nested/target.lua", "function directory_other() end\n"
    .. "function directory_target() return \"SOURCE_RECOVERABLE\" end\n")
  write(fx, "launch/scoped/unsupported.xyz", "function directory_wrong() end\n")
  write(fx, "launch/世界 dir/file.lua", "function unicode_target() end\n")
end

-- Give the script enough text to use the large-paste path, regardless of where it runs.
function builders.large_paste(fx, script)
  local folder = path.join(path.dir(path.dir(arg[0])), "ui/gui/testdata/headless")
  local source = assert(fs.read(path.join(folder, script .. ".txt")))
  local file = source:match("\npaste file (src/[%w_]+%.[%w]+)%s")
  if not file then die("no paste file in " .. script) end
  local lines = {}
  for line = 1, 240 do lines[line] = ("Paste fixture line %03d.\n"):format(line) end
  write(fx, path.join("launch", file), table.concat(lines))
end

-- Three sessions in an order other than their creation, one titled, for fixture_sessions.txt:
-- the newest is listed first, and a title event names a session.
function builders.fixture_sessions(fx)
  session(fx, "f_old", "2026-01-01T10:00:00.000Z", { "user", "the oldest prompt" })
  session(fx, "f_new", "2026-01-03T10:00:00.000Z",
    { "user", "the newest prompt", "agent", "The newest answer." })
  session(fx, "f_mid", "2026-01-02T10:00:00.000Z",
    { "user", "a middle prompt", "title", "The titled middle" })
end

-- Claude Code aliases come from the runner. Subscription rows stand in for a live catalog.
local REPO = path.dir(path.dir(arg[0]))

local function source_of(relative)
  local text = fs.read(path.join(REPO, relative))
  if not text then die("cannot read " .. relative) end
  return text
end

local function claude_code_models()
  local text = source_of("server/src/runner/claude.zig")
  local provider = text:match('pub const PROVIDER = "([^"]+)";')
  local block = text:match("pub const MODELS = %[_%]agent_module%.Model{(.-)\n};")
  if not provider or not block then die("no MODELS in claude.zig") end
  local models = {}
  for id, name in block:gmatch('%.id = "([^"]+)",%s*%.name = "([^"]+)"') do
    models[#models + 1] = { provider = provider, id = id, name = name }
  end
  if #models == 0 then die("no models in claude.zig MODELS") end
  return models
end

local function subscription_models()
  local text = source_of("ui/gui/testdata/headless/claude_subscription_data/catalog.json")
  local rows = json.decode(text)
  if type(rows) ~= "table" or #rows == 0 or #rows > 32 then
    die("invalid subscription catalog fixture")
  end
  return rows
end

-- A cold Claude Code launch session (`--backends`, ui/gui/headless_run.zig Backends): it lists
-- Claude Code's and the subscription's models; a subscription pick moves it to the native agent,
-- whose fake transport opens with "Fake Model" and lists the subscription's models.
function builders.claude_subscription(fx)
  local subscription = subscription_models()
  local fake = { provider = "fake", id = "Fake Model", name = "Fake Model" }
  local native = { fake }
  for _, model in ipairs(subscription) do native[#native + 1] = model end
  local file = path.join(fx.base, "backends.json")
  local ok, err = fs.write(file, json.encode({ claude_code = claude_code_models(),
    subscription = subscription, native = native, native_model = fake }))
  if not ok then die(tostring(err)) end
  fx.args[#fx.args + 1] = "--backends"
  fx.args[#fx.args + 1] = file
end

-- The checker gives this builder the case's private HOME, beside BASE.
function builders.themes_custom(fx)
  local home = assert(env.get("HOME"))
  local case = path.dir(fx.base)
  assert(home == path.join(case, "home"))
  assert(safe_root.check(case, nil, home, fx.base))
  local dir = path.join(home, ".ymir", "themes")
  assert(fs.mkdir(dir))
  assert(safe_root.check(case, nil, dir))
  assert(fs.write(path.join(dir, "p.json"), json.encode({ version = 1, name = "Plum",
    ui = { canvas = "#21192b" }, code = { string = "#ff99cc" } }) .. "\n"))
  assert(fs.write(path.join(dir, "fixture-broken.json"), json.encode({ version = 1,
    name = "Broken Fixture", ui = { unknown = "#ffffff" } }) .. "\n"))
  builders.themes_matrix(fx)
end

function builders.theme_accent(fx)
  local case = path.dir(fx.base)
  local home = assert(env.get("HOME"))
  assert(home == path.join(case, "home"))
  local dir = path.join(home, ".ymir", "themes")
  assert(safe_root.check(case, nil, dir))
  assert(fs.mkdir(dir))
  local repo_dir = path.dir(path.dir(arg[0]))
  local sample = "examples/themes/accent-buttons.json"
  local data = assert(fs.read(path.join(repo_dir, sample)))
  assert(fs.write(path.join(dir, path.base(sample)), data))
  builders.themes_matrix(fx)
end

-- Start with the same two palette choices as the matrix, not the window's own defaults.
function builders.themes_matrix(fx)
  write(fx, "state.json", json.encode({ version = 1,
    settings = { theme_ui = "amp", theme_code = "amp" } }) .. "\n")
end

function builders.themes_diff(fx)
  local file = "owner.odin"
  repo(fx, "launch", { [file] = [[package demo
// old comment remains readable
Owner :: struct { count: int }
main :: proc() {
    value := false
    if value { old_call("old") }
}
]] })
  git(fx, "launch", { "checkout", "-qb", "feat" })
  write(fx, path.join("launch", file), [[package demo
// new comment remains readable
Owner :: struct { count: int }
main :: proc() {
    value := true
    if value { warm_call("rose", 42) }
}
]])
  git(fx, "launch", { "add", "--", file })
  git(fx, "launch", { "commit", "-qm", "change" })
  local diff = git(fx, "launch", { "diff", "--no-color", "--no-ext-diff", "--no-renames",
    "main", "feat", "--", file })
  assert(diff and #diff > 0)
  write(fx, "changes.patch", diff)
  builders.themes_matrix(fx)
end

-- A clean repository with a remote name but no remote access.
function builders.pull_requests(fx)
  repo(fx, "launch", { ["a.txt"] = "a\n" })
  git(fx, "launch", { "remote", "add", "origin", "https://github.com/acme/rocket.git" })
  write(fx, "state.json", json.encode({ version = 1,
    projects = { path.join(fx.base, "launch") } }) .. "\n")
  mkdir(fx, "github")
  local source = path.join(path.dir(path.dir(arg[0])), "ui/gui/testdata/github")
  for _, name in ipairs({ "user.json",
    "graphql_repo_acme_rocket_is_pr_is_open_sort_updated-desc.json",
    "graphql_repo_acme_rocket_is_pr_is_open_author_me_sort_updated-desc.json",
    "repos_acme_rocket_pulls_12.json", "repos_acme_rocket_pulls_12_files.json",
    "repos_acme_rocket_pulls_12_reviews.json", "repos_acme_rocket_pulls_12_comments.json",
    "repos_acme_rocket_issues_12_comments.json",
    "repos_acme_rocket_commits_abc1234def5678_check-runs.json",
    "repos_acme_rocket_commits_abc1234def5678_status.json" }) do
    write(fx, path.join("github", name), assert(fs.read(path.join(source, name))))
  end
end

-- A clean repository with a nested file, a 60-line source file and two non-text files.
function builders.files_tree(fx)
  local lines = {}
  for n = 1, 60 do lines[n] = ("line %d of main\n"):format(n) end
  local png = "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489" ..
    "0000000d4944415478da63fccfc0f01f00050102015fc8f1d20000000049454e44ae426082"
  repo(fx, "launch", {
    [".gitignore"] = "secret.log\n",
    ["secret.log"] = "do not list me\n",
    ["README.md"] = "# Title here\n\nSome **bold** words.\n",
    ["src/main.txt"] = table.concat(lines),
    ["src/nested/deep.txt"] = "hello deep\n",
    ["logo.png"] = png:gsub("..", function(pair) return string.char(tonumber(pair, 16)) end),
    ["blob.bin"] = string.rep("\0", 3000),
  })
end

-- A working file with flowcharts and a sequence diagram in the uncommitted changes.
function builders.md_mermaid(fx)
  repo(fx, "launch", { ["flow.md"] = "# Flow\n" })
  write(fx, "launch/flow.md", [[
# Flow

```mermaid
flowchart TD
  A[Prompt typed] --> B{Agent busy?}
  B -->|yes| Q[Queued]
  B -->|no| S([Sent])
  Q -. run ends .-> S
  S --> D((Done))
  D --> A
```

```mermaid
graph LR
  ui[ymir] ==> agent[agent rpc] --> llm[(model)]
  agent --> tools & files
```

```mermaid
sequenceDiagram
  participant U as User
  participant Y as ymir
  participant P as agent
  U->>Y: Enter
  Y->>P: prompt
  loop streaming
    P-->>Y: message_update
  end
  Note right of P: compaction
  P-->>Y: agent_end
  Y->>Y: queue_next
```
]])
  local diff = git(fx, "launch", { "diff", "--no-color", "--no-ext-diff", "--no-renames",
    "HEAD", "--", "flow.md" })
  assert(diff and #diff > 0)
  write(fx, "changes.patch", diff)
end

-- The scripts of each builder.
local USES = {
  md_mermaid = { "md_mermaid" },
  sidebar_dots = { "sidebar_dots", "a11y_status", "host_stale", "qa2_bg_events", "qa_agent_exit",
    "vis2_worker_result", "vis3_new", "vis3_sidebar", "reopen_sessions", "settings_leave" },
  worker_menu = { "menu_covers", "dismiss_workers", "sidebar_reason_arrow" },
  sidebar_menus = { "sidebar_menus", "a11y_keys_tips", "a11y_keys_palette",
    "sidebar_hide", "wave2_menus",
    "wave3_end_shortcuts", "tooltip" },
  btw = { "btw", "btw_mode", "oracle", "tabs_follow", "queue_images_btw",
    "queue_images_sessions" },
  view_keep = { "view_keep", "draft_image_deleted" },
  memory_release = { "memory_release" },
  panel_keep = { "panel_keep" },
  perf_resize = { "perf_resize" },
  rail_long = { "rail_long" },
  sidebar_fold_height = { "sidebar_fold_height" },
  mention_nav = { "mention_nav" },
  mention_symbols = { "mention_symbols" },
  large_paste = { "paste_replace", "text_edit_basics" },
  fixture_sessions = { "fixture_sessions" },
  claude_subscription = { "claude_subscription_models", "claude_subscription_kept" },
  themes_custom = { "themes_custom" },
  theme_accent = { "wave1_text_btns" },
  themes_diff = { "themes_diff" },
  themes_matrix = { "themes_matrix" },
  files_tree = { "files_chip", "files_inset", "files_tree", "files_view", "wave1_files_btns" },
  pull_requests = { "pr_list", "pr_list_keys" },
}

local builder_of = {}
for builder, scripts in pairs(USES) do
  if not builders[builder] then die("USES names no builder " .. builder) end
  for _, script in ipairs(scripts) do
    if builder_of[script] then die(script .. " has two builders") end
    builder_of[script] = builder
  end
end

local function build(script, base)
  local builder = builder_of[script]
  if not builder then die("no fixture for " .. script) end
  assert(safe_root.check(base, nil))
  if not fs.is_dir(base) then die("no folder " .. base) end
  assert(#assert(fs.list(base)) == 0, "fixture base must be empty")
  local fx = new_fixture(base)
  fx.home, fx.tmp = path.join(base, "home"), path.join(base, "tmp")
  assert(safe_root.check(base, nil, fx.home, fx.tmp))
  assert(fs.mkdir(fx.home))
  assert(fs.mkdir(fx.tmp))
  mkdir(fx, "launch")
  builders[builder](fx, script)
  local sessions = {}
  for _, s in ipairs(fx.sessions) do sessions[#sessions + 1] = s end
  table.sort(sessions, function(a, b)
    if a.created ~= b.created then return a.created < b.created end
    return a.order < b.order
  end)
  local lines = {}
  for _, s in ipairs(sessions) do
    for _, line in ipairs(s.lines) do lines[#lines + 1] = line end
  end
  local text = #lines > 0 and table.concat(lines, "\n") .. "\n" or ""
  local ok, err = fs.write(path.join(base, "fixture.jsonl"), text)
  if not ok then die(tostring(err)) end
  for _, a in ipairs(fx.args) do print(a) end
end

if arg[1] == "--list" and #arg == 1 then
  local names = {}
  for script in pairs(builder_of) do names[#names + 1] = script end
  table.sort(names)
  for _, name in ipairs(names) do print(name) end
elseif #arg == 2 then
  build(arg[1], arg[2])
else
  io.stderr:write("usage: ymir-server script tools/headless_fixture.lua (--list | SCRIPT BASE)\n")
  os.exit(2)
end
