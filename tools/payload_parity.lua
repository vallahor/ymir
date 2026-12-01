-- Provider payload parity: the requests that the reference server and this server send to the model provider for the
-- same scripted session, compared part by part.
--
--   ymir-server script tools/payload_parity.lua REF_BIN ZIG_BIN FAKE_PROVIDER [OUT] [CASE...]
--
-- Each case is a JSON file in tools/payload_cases/ (approved.json is the list of approved differences):
--   name, about     the case name and what it covers
--   tools           the tools mode, set on both servers with YMIR_TOOLS (approved.json: the defaults differ)
--   settings        extra keys of STATE/settings.json (model fake/m, sandbox off and mode full are always set)
--   project_settings  <project>/.ymir/local/settings.json (the reference reads policy only there)
--   capture         "fake" (default): FAKE_PROVIDER answers and logs each body; "head": a one-shot `nc -l`
--                   listener answers one text reply and records the whole request (request line, headers, body)
--   files           extra fixture files: {path = text}
--   rules           FAKE_PROVIDER rules: {role, mark, tool, args}; args is a JSON value (a tool call) or text
--   answer          the text of every request no rule matches
--   wire            "chat" (default): FAKE_PROVIDER on the OpenAI chat wire, model fake/m | "anthropic": the Anthropic
--                   Messages wire, model anthropic/claude-opus-5-5 through a Lua provider plugin on both servers (the
--                   built-in host is fixed on both), answered and recorded by tools/payload_anthropic_fake.lua (every
--                   request with its request line and headers)
--   answers         wire anthropic: the answer of each request in order ({thinking?, signature?, text?, tool?, args?});
--                   the requests after the last one get `answer` as text
--   steps           {turn=TEXT, ms?, images?}: a turn and its turn.completed (images: {mime_type, base64}) | {start=TEXT}: turn/start without a wait (a
--                   steer while a turn runs) | {sleep=MS} | {method=NAME, params?} ("$S" in params is the session)
-- Both servers run as a host on a Unix socket with a private HOME and state, on the same fixture project. The
-- requests are compared after the normalisation below and nothing else: the arm folder (project, state, home), the
-- session id, run ids, tool call ids, dates, clock times, elapsed and active durations, port numbers, the request id
-- headers and the arm's own notice nonces (see notice_nonces).
-- OUT (default $TMPDIR/payload-parity) keeps each arm's requests, events and driver log, and report.md with every
-- differing part. Prints one line per case and its first difference. Exit 0 when every request is the same or
-- differs only by an approved difference, 1 otherwise, 2 on a usage error.

local CASES = 'tools/payload_cases'
local TURN_MS = 60000
local PATH_ENV = 'PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin'
local SNIP = 80
local GIT_ENV = {
  GIT_AUTHOR_NAME = 'payload', GIT_AUTHOR_EMAIL = 'payload@example.com', GIT_AUTHOR_DATE = '2026-01-01T00:00:00Z',
  GIT_COMMITTER_NAME = 'payload', GIT_COMMITTER_EMAIL = 'payload@example.com',
  GIT_COMMITTER_DATE = '2026-01-01T00:00:00Z',
}
-- The fixture project: the same files and the same commit on both arms.
local FIXTURE = {
  ['.gitignore'] = '.ymir/\n',
  ['AGENTS.md'] = '# Fixture rules\n\n- Keep the notes short.\n',
  ['README.md'] = '# Fixture\n\nA small project for the payload parity check.\n',
  ['src/notes.txt'] = 'alpha\nbravo\ncharlie\n',
  ['src/app.py'] = 'def add(a, b):\n    return a + b\n',
  ['src/util.js'] = 'export function twice(x) {\n  return 2 * x;\n}\n',
}

local function fail(code, text)
  io.stderr:write('payload_parity: ' .. text .. '\n')
  os.exit(code)
end

local SELF_TEST = arg[1] == '--self-test'
local ARMS, FAKE, OUT, only, one
if not SELF_TEST then
  if not arg[3] then fail(2, 'usage: payload_parity.lua REF_BIN ZIG_BIN FAKE_PROVIDER [OUT] [CASE...]') end
  ARMS = {{name = 'ref', bin = arg[1]}, {name = 'zig', bin = arg[2]}}
  FAKE = arg[3]
  OUT = arg[4] or ((env.get('TMPDIR') or '/tmp') .. '/payload-parity')
  only, one = {}, nil
  if arg[5] == '--case' then one = arg[6] else for i = 5, #arg do only[arg[i]] = true end end
end

local function run(argv, opts)
  local r = proc.run(argv, opts)
  if not r.ok then fail(1, table.concat(argv, ' ') .. ': ' .. tostring(r.error) .. ' ' .. tostring(r.stderr)) end
  return r
end

local function write(path, text)
  run({'/bin/mkdir', '-p', path:match('^(.*)/[^/]*$')})
  assert(fs.write(path, text))
end

-- JSON text scanning that keeps the bytes and the key order of a body.
local function skip_ws(s, i) return s:find('[^ \t\r\n]', i) or #s + 1 end

-- Bytes, not one-byte strings: the script arena never frees, so the scan allocates nothing.
local QUOTE, BACKSLASH, COMMA, OPEN_ARRAY, CLOSE_ARRAY, OPEN_OBJECT, CLOSE_OBJECT = 34, 92, 44, 91, 93, 123, 125

local function value_end(s, i)
  local c = s:byte(i)
  if c == QUOTE then
    local j = i + 1
    while true do
      local k = s:find('["\\]', j)
      if not k then return #s end
      if s:byte(k) == BACKSLASH then j = k + 2 else return k end
    end
  elseif c == OPEN_OBJECT or c == OPEN_ARRAY then
    local depth, j = 0, i
    while j <= #s do
      local k = s:find('[%[%]{}"]', j)
      if not k then return #s end
      local d = s:byte(k)
      if d == QUOTE then
        j = value_end(s, k) + 1
      else
        depth = depth + ((d == OPEN_OBJECT or d == OPEN_ARRAY) and 1 or -1)
        if depth == 0 then return k end
        j = k + 1
      end
    end
    return #s
  end
  local k = s:find('[,%]}]', i)
  return (k or #s + 1) - 1
end

-- The members of the object or array at s[i]: {key (objects), first, last}.
local function members(s, i)
  local out = {}
  local close = s:byte(i) == OPEN_OBJECT and CLOSE_OBJECT or CLOSE_ARRAY
  local j = skip_ws(s, i + 1)
  while j <= #s and s:byte(j) ~= close do
    local key
    if close == CLOSE_OBJECT then
      local e = value_end(s, j)
      key = s:sub(j + 1, e - 1)
      j = skip_ws(s, skip_ws(s, e + 1) + 1)
    end
    local e = value_end(s, j)
    out[#out + 1] = {key = key, first = j, last = e}
    j = skip_ws(s, e + 1)
    if s:byte(j) ~= COMMA then break end
    j = skip_ws(s, j + 1)
  end
  return out
end

local SPLIT = {messages = true, tools = true, system = true, input = true}

-- A body's parts in order: the top-level keys, then each field; the elements of messages, tools, system and input,
-- each content element before its whole message.
local function body_parts(s)
  local list = {}
  local i = skip_ws(s, 1)
  if s:sub(i, i) ~= '{' then return {{name = 'body', text = s}} end
  local keys = {}
  local fields = members(s, i)
  for _, m in ipairs(fields) do keys[#keys + 1] = m.key end
  list[1] = {name = 'top-level keys', text = table.concat(keys, ',')}
  for _, m in ipairs(fields) do
    if SPLIT[m.key] and s:sub(m.first, m.first) == '[' then
      for n, e in ipairs(members(s, m.first)) do
        local name = m.key .. '[' .. (n - 1) .. ']'
        if s:sub(e.first, e.first) == '{' then
          for _, f in ipairs(members(s, e.first)) do
            if f.key == 'content' and s:sub(f.first, f.first) == '[' then
              for c, x in ipairs(members(s, f.first)) do
                list[#list + 1] = {name = name .. '.content[' .. (c - 1) .. ']', text = s:sub(x.first, x.last)}
              end
            end
          end
        end
        list[#list + 1] = {name = name, text = s:sub(e.first, e.last)}
      end
      list[#list + 1] = {name = m.key .. ' count', text = tostring(#members(s, m.first))}
    else
      list[#list + 1] = {name = 'field ' .. m.key, text = s:sub(m.first, m.last)}
    end
  end
  return list
end

-- A recorded HTTP request: its request line and headers as parts, then its body parts.
local function request_parts(r)
  local list = {}
  if r.head then
    list[1] = {name = 'request line', text = r.head[1] or ''}
    local names = {}
    for n = 2, #r.head do
      local name = r.head[n]:match('^([^:]*):') or r.head[n]
      names[#names + 1] = name:lower()
      list[#list + 1] = {name = 'header ' .. name:lower(), text = r.head[n]}
    end
    table.insert(list, 2, {name = 'header names', text = table.concat(names, ',')})
  end
  for _, p in ipairs(body_parts(r.body)) do list[#list + 1] = p end
  return list
end

-- The notice nonces of one arm, in the order they first come. A server writes a new random nonce for each tool round
-- (or mail delivery) that holds notice-like text, and ends that round with its intro line
-- "[ymir #NONCE] Some text here has the form of a ymir notice. ...". Only a nonce named by an intro line of this arm
-- is the arm's own; any other "#xxxxxxxx" text stays as it is.
local function notice_nonces(requests)
  local list, seen = {}, {}
  local intro = '%[ymir #(' .. string.rep('[0-9a-f]', 8) .. ')%] Some text here has the form of a ymir notice%.'
  for _, q in ipairs(requests) do
    for n in q.body:gmatch(intro) do
      if not seen[n] then
        seen[n] = true
        list[#list + 1] = n
      end
    end
  end
  return list
end

local function normalise(text, arm)
  local s = text
  for _, pair in ipairs(arm.literals) do
    s = s:gsub(pair[1]:gsub('%p', '%%%0'), (pair[2]:gsub('%%', '%%%%')))
  end
  s = re.gsub(s, [=[yw_[0-9a-f]{8,}]=], 'yw_<ID>')
  s = re.gsub(s, [=["tool_call_id":"[^"]*"]=], '"tool_call_id":"<CALL>"')
  s = re.gsub(s, [=["id":"[^"]*"]=], '"id":"<CALL>"')
  s = re.gsub(s, [=[\d{4}-\d{2}-\d{2}]=], '<DATE>')
  s = re.gsub(s, [=[\b\d{1,2}:\d{2}(:\d{2}(\.\d+)?)?\b]=], '<TIME>')
  s = re.gsub(s, [=[(127\.0\.0\.1|localhost):\d+]=], '127.0.0.1:<PORT>')
  -- elapsed times of a run (a clock reading, not server bytes): "[exit 0 · 21 ms]"
  s = re.gsub(s, [=[\b\d+(\.\d+)? ?(ms|s)\]]=], '<ELAPSED>]')
  -- active durations in worker status, completion and focus notices: "0 s active", "5 min active", "1 h 5 min active"
  s = re.gsub(s, [=[\b(?:\d+ h )?\d+(?:\.\d+)? ?(?:ms|s|min|d) active\b]=], '<ACTIVE> active')
  s = re.gsub(s, [=[(?i)((x-)?(client-)?request-id: )[^\r\n]*]=], 'request-id: <RID>')
  return s
end

local function approve(text, approved)
  local s = text
  for _, a in ipairs(approved) do
    if a.pattern then s = re.gsub(s, a.pattern, '<APPROVED ' .. a.id .. '>') end
  end
  return s
end

local function first_diff(a, b)
  local n = math.min(#a, #b)
  for i = 1, n do
    if a:byte(i) ~= b:byte(i) then return i end
  end
  return n + 1
end

local function snip(s, at)
  local from = math.max(1, at - 20)
  return (s:sub(from, from + SNIP - 1):gsub('\r', '\\r'):gsub('\n', '\\n'))
end

-- The byte change from normalisation and approved wording must match the HTTP Content-Length
-- difference, and each arm's Content-Length must match its own raw body length.
local function explained_length(ref, zig, x, y, approved)
  local old = x:match('^Content%-Length: (%d+)$')
  local new = y:match('^Content%-Length: (%d+)$')
  if not old or not new then return false, false end
  local ref_len, zig_len = tonumber(old), tonumber(new)
  if tostring(ref_len) ~= old or tostring(zig_len) ~= new then return false, false end
  if ref.raw_len and ref_len ~= ref.raw_len then return false, false end
  if zig.raw_len and zig_len ~= zig.raw_len then return false, false end
  local norm_delta = ((zig.raw_len or #zig.body) - #zig.body) - ((ref.raw_len or #ref.body) - #ref.body)
  local approved_delta = 0
  for _, a in ipairs(approved) do
    if a.pattern and a.content_length then
      local ref_bytes = #ref.body - #re.gsub(ref.body, a.pattern, '')
      local zig_bytes = #zig.body - #re.gsub(zig.body, a.pattern, '')
      approved_delta = approved_delta + (zig_bytes - ref_bytes)
    end
  end
  local delta = norm_delta + approved_delta
  return zig_len - ref_len == delta, approved_delta ~= 0
end

-- The differing parts of two requests: {name, ref, zig} with SNIP bytes from 20 before the first differing byte.
local function compare(ref, zig, approved)
  local a, b = request_parts(ref), request_parts(zig)
  local by_name, names, seen = {}, {}, {}
  for _, p in ipairs(b) do by_name[p.name] = p.text end
  for _, p in ipairs(a) do names[#names + 1] = p.name; seen[p.name] = p.text end
  for _, p in ipairs(b) do
    if seen[p.name] == nil then names[#names + 1] = p.name end
  end
  local raw, out = false, {}
  for _, name in ipairs(names) do
    local x, y = seen[name] or '(none)', by_name[name] or '(none)'
    if name == 'header content-length' then
      local ok, used_approved = explained_length(ref, zig, x, y, approved)
      if not ok then
        local rx, ry = x, y
        if rx == ry or (ref.raw_len and rx ~= 'Content-Length: ' .. ref.raw_len)
          or (zig.raw_len and ry ~= 'Content-Length: ' .. zig.raw_len) then
          if ref.raw_len then rx = rx .. ' (raw ' .. ref.raw_len .. ')' end
          if zig.raw_len then ry = ry .. ' (raw ' .. zig.raw_len .. ')' end
        end
        local at = first_diff(rx, ry)
        out[#out + 1] = {name = name, ref = snip(rx, at), zig = snip(ry, at)}
      elseif x ~= y and used_approved then
        raw = true
      end
    elseif x ~= y then
      raw = true
      local ax, ay = approve(x, approved), approve(y, approved)
      if ax ~= ay then
        local at = first_diff(ax, ay)
        out[#out + 1] = {name = name, ref = snip(ax, at), zig = snip(ay, at)}
      end
    end
  end
  if #out > 0 then return 'DIFFERS', out end
  return raw and 'approved' or 'same', out
end

local function self_test()
  local empty_arm = {literals = {}}
  local function norm_req(raw_body, cl_override)
    return {
      head = {'POST /v1/messages HTTP/1.1', 'Content-Length: ' .. tostring(cl_override or #raw_body)},
      raw_len = #raw_body,
      body = normalise(raw_body, empty_arm),
    }
  end
  -- Volatile timing normalisation.
  assert(normalise('[exit 0 · 4 ms]', empty_arm) == '[exit 0 · <ELAPSED>]')
  assert(normalise('[exit 0 · 103 ms]', empty_arm) == '[exit 0 · <ELAPSED>]')
  assert(normalise('1 turns, 105 tokens, 0 s active; answer cost', empty_arm)
    == '1 turns, 105 tokens, <ACTIVE> active; answer cost')
  assert(normalise('1 turns, 105 tokens, 12 s active; answer cost', empty_arm)
    == '1 turns, 105 tokens, <ACTIVE> active; answer cost')
  assert(normalise('500 ms active, 5 min active, 1 h 5 min active, 2 d active', empty_arm)
    == '<ACTIVE> active, <ACTIVE> active, <ACTIVE> active, <ACTIVE> active')
  assert(normalise('short sentences, active verbs, 1 active item', empty_arm)
    == 'short sentences, active verbs, 1 active item')
  -- Pure normalisation Content-Length delta (elapsed ms digit count).
  do
    local s, parts = compare(
      norm_req('{"text":"hi\\n[exit 0 · 4 ms]"}'),
      norm_req('{"text":"hi\\n[exit 0 · 10 ms]"}'),
      {}
    )
    assert(s == 'same' and #parts == 0, 'elapsed delta: ' .. s)
  end
  -- Pure normalisation Content-Length delta (active seconds digit count).
  do
    local s, parts = compare(
      norm_req('{"text":"0 s active; done"}'),
      norm_req('{"text":"12 s active; done"}'),
      {}
    )
    assert(s == 'same' and #parts == 0, 'active delta: ' .. s)
  end
  -- Combined approved pattern + normalised elapsed delta (a4 request 6 shape).
  do
    local appr = {{id = 'hint', pattern = 'a(?: extra)? b', content_length = true}}
    local s, parts = compare(
      norm_req('{"text":"a b [exit 0 · 4 ms]"}'),
      norm_req('{"text":"a extra b [exit 0 · 10 ms]"}'),
      appr
    )
    assert(s == 'approved' and #parts == 0, 'combined delta: ' .. s)
  end
  -- Negative: unexplained Content-Length header mismatch still fails.
  do
    local ref = norm_req('{"text":"hi\\n[exit 0 · 4 ms]"}')
    local zig = norm_req('{"text":"hi\\n[exit 0 · 10 ms]"}', 999)
    local s, parts = compare(ref, zig, {})
    assert(s == 'DIFFERS' and #parts == 1 and parts[1].name == 'header content-length', 'header mismatch: ' .. s)
  end
  -- Negative: unexplained body byte difference still fails both body and Content-Length.
  do
    local s, parts = compare(
      norm_req('{"text":"hi\\n[exit 0 · 4 ms]"}'),
      norm_req('{"text":"hi!\\n[exit 0 · 10 ms]"}'),
      {}
    )
    assert(s == 'DIFFERS' and #parts >= 2 and parts[1].name == 'header content-length', 'body mismatch: ' .. s)
  end
  -- Negative: lying Content-Length matching ref's number despite differing raw_len still fails.
  do
    local ref = norm_req('{"text":"hi\\n[exit 0 · 4 ms]"}')
    local zig = norm_req('{"text":"hi\\n[exit 0 · 10 ms]"}', ref.raw_len)
    local s, parts = compare(ref, zig, {})
    assert(s == 'DIFFERS' and #parts == 1 and parts[1].name == 'header content-length', 'lying cl: ' .. s)
  end
  -- Negative: approved + timing delta plus one unexplained extra byte still fails.
  do
    local appr = {{id = 'hint', pattern = 'a(?: extra)? b', content_length = true}}
    local s, parts = compare(
      norm_req('{"text":"a b [exit 0 · 4 ms]"}'),
      norm_req('{"text":"a extra b! [exit 0 · 10 ms]"}'),
      appr
    )
    assert(s == 'DIFFERS' and #parts >= 2 and parts[1].name == 'header content-length', 'approved+extra: ' .. s)
  end
  print('payload_parity self-test: OK')
end

if SELF_TEST then
  self_test()
  os.exit(0)
end

local function rules_text(case)
  local lines = {}
  for _, r in ipairs(case.rules or {}) do
    local args = type(r.args) == 'string' and r.args or json.encode(r.args)
    lines[#lines + 1] = table.concat({r.role, r.mark, r.tool, args}, '\t')
  end
  return table.concat(lines, '\n') .. '\n'
end

local ANTHROPIC_MODEL = 'anthropic/claude-opus-5-5'
local PLUGIN_ID = 'local-anthropic'

-- The Lua provider plugin that points the anthropic provider at the recording fake. Every other operation (the
-- reference's provider.anthropic.request) gets its input back unchanged.
local function plugin_source(base)
  local register = json.encode({{kind = 'provider', id = 'anthropic', wire = 'anthropic', base = base, override = true,
    key_env = 'ANTHROPIC_API_KEY', models = {{id = 'claude-opus-5-5', name = 'Claude Opus 5.5', window = 1000000}}}})
  return 'return function(operation, input)\n  if operation == "register" then return [==[' .. register
    .. ']==] end\n  return input\nend\n'
end

local function head_answer(text)
  local body = 'data: ' .. json.encode({choices = {{delta = {content = text}, finish_reason = 'stop'}}}) .. '\n\n'
    .. 'data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":1}}\n\ndata: [DONE]\n\n'
  return 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ' .. #body
    .. '\r\nConnection: close\r\n\r\n' .. body
end

-- One arm of a case: the fixture, both settings files, the provider, the host and the steps. Returns its requests.
local function run_arm(case, arm, port)
  local base = OUT .. '/' .. case.name .. '/' .. arm.name
  fs.remove_tree(base)
  local proj, state, home = base .. '/proj', base .. '/state', base .. '/home'
  run({'/bin/mkdir', '-p', proj, home, base .. '/tmp', state .. '/run/host'})
  run({'/bin/chmod', '700', state .. '/run', state .. '/run/host'})
  for path, text in pairs(FIXTURE) do write(proj .. '/' .. path, text) end
  for path, text in pairs(case.files or {}) do write(proj .. '/' .. path, text) end
  run({'git', 'init', '-q', '-b', 'main'}, {cwd = proj, env = GIT_ENV})
  run({'git', 'add', '-A'}, {cwd = proj, env = GIT_ENV})
  run({'git', 'commit', '-q', '-m', 'Fixture.'}, {cwd = proj, env = GIT_ENV})
  local anthropic = case.wire == 'anthropic'
  local model = anthropic and ANTHROPIC_MODEL or 'fake/m'
  local settings = {model = model, sandbox = 'off', mode = 'full', effort_escalate = 'off', tools_mode = case.tools}
  for k, v in pairs(case.settings or {}) do settings[k] = v end
  write(state .. '/settings.json', json.encode(settings))
  if case.project_settings then write(proj .. '/.ymir/local/settings.json', json.encode(case.project_settings)) end
  write(base .. '/rules', rules_text(case))
  local log = {}
  local function note(s)
    log[#log + 1] = s
    fs.write(base .. '/driver.log', table.concat(log, '\n') .. '\n')
  end
  local envs = {'/usr/bin/env', '-i', 'HOME=' .. home, 'YMIR_STATE_DIR=' .. state, PATH_ENV, 'LANG=en_US.UTF-8',
    'USER=' .. (env.get('USER') or 'payload'), 'TMPDIR=' .. base .. '/tmp', 'YMIR_TOOLS=' .. case.tools}
  if env.get('YMIR_FFF_LIB') then envs[#envs + 1] = 'YMIR_FFF_LIB=' .. env.get('YMIR_FFF_LIB') end
  -- The reference runner finds the global layer (STATE/settings.json beside ymir.db) only through YMIR_STATE_DB;
  -- without it the reference runs on the default settings.
  if arm.name == 'ref' then envs[#envs + 1] = 'YMIR_STATE_DB=' .. json.encode({db = state .. '/ymir.db'}) end
  local handles, listener, fake = {}, nil, nil
  local url
  local fake_out = base .. '/requests.jsonl'
  local ok, why = pcall(function()
    if anthropic then
      -- The reference takes the base as the whole Messages URL; this server adds /messages to it.
      local pdir = base .. '/plugin/' .. PLUGIN_ID
      write(pdir .. '/plugin.json', json.encode({id = PLUGIN_ID, version = '0.1.0', contract = 1, experimental = true,
        runtime = 'lua', roles = 'both', entry = 'plugin.lua'}))
      write(pdir .. '/plugin.lua',
        plugin_source('http://127.0.0.1:' .. port .. (arm.name == 'ref' and '/v1/messages' or '/v1')))
      local flags = arm.name == 'ref' and {'--project', proj} or {'--root', proj, '--state', state}
      for _, action in ipairs({{'install', pdir}, {'trust', PLUGIN_ID}, {'enable', PLUGIN_ID}}) do
        local argv = {}
        for _, v in ipairs(envs) do argv[#argv + 1] = v end
        for _, v in ipairs({arm.bin, 'plugin', action[1], action[2]}) do argv[#argv + 1] = v end
        for _, v in ipairs(flags) do argv[#argv + 1] = v end
        local r = run(argv, {cwd = proj})
        note('plugin ' .. action[1] .. ': ' .. (r.stdout or '') .. (r.stderr or ''))
      end
      local main
      for _, st in ipairs(case.steps) do
        main = main or st.turn
      end
      write(base .. '/answers.json', json.encode({answers = case.answers or {}, text = case.answer or 'TURN-DONE',
        main = main}))
      fake = assert(proc.spawn({ARMS[2].bin, 'script', (arg[0]:gsub('payload_parity%.lua$', 'payload_anthropic_fake.lua')),
        tostring(port), base .. '/answers.json', fake_out}))
      handles[#handles + 1] = fake
      for _ = 1, 100 do
        if fs.exists(fake_out .. '.ready') then break end
        time.sleep(0.1)
      end
      assert(fs.exists(fake_out .. '.ready'), 'the Anthropic fake did not start: ' .. fake:stderr())
    elseif case.capture == 'head' then
      listener = assert(proc.spawn({'/usr/bin/nc', '-l', '127.0.0.1', tostring(port)},
        {stdin = head_answer(case.answer or 'TURN-DONE')}))
      handles[#handles + 1] = listener
      url = 'http://127.0.0.1:' .. port .. '/v1'
      time.sleep(0.3)
    else
      local argv = {}
      for _, v in ipairs(envs) do argv[#argv + 1] = v end
      for _, v in ipairs({FAKE, '--rules', base .. '/rules', '--text', case.answer or 'TURN-DONE', '--log',
        base .. '/requests.jsonl'}) do argv[#argv + 1] = v end
      local fake = assert(pty.spawn(argv, {cwd = proj, cols = 200, rows = 5}))
      handles[#handles + 1] = fake
      assert(fake:wait_for('/v1', 10000), 'the fake provider did not start')
      url = assert(fake:screen():match('http://127%.0%.0%.1:%d+/v1'))
    end
    local argv = {}
    for _, v in ipairs(envs) do argv[#argv + 1] = v end
    -- The project is trusted on both: the reference takes --trust DIR, this server YMIR_TRUST_ROOTS.
    local provider = anthropic and {'ANTHROPIC_API_KEY=fake-key'}
      or {'YMIR_PROVIDER_FAKE_URL=' .. url, 'YMIR_PROVIDER_FAKE_MODELS=m'}
    for _, v in ipairs(provider) do argv[#argv + 1] = v end
    for _, v in ipairs({'YMIR_MODEL=' .. model, 'YMIR_TRUST_ROOTS=' .. proj, arm.bin}) do argv[#argv + 1] = v end
    if arm.name == 'ref' then
      argv[#argv + 1] = '--trust'
      argv[#argv + 1] = proj
    end
    for _, v in ipairs({'--host', '--listen', 'unix:' .. base .. '/sock', '--project', proj, '--state', state}) do argv[#argv + 1] = v end
    local host = assert(proc.spawn(argv, {cwd = proj}))
    handles[#handles + 1] = host
    local socket
    for _ = 1, 50 do
      local line, err = host:read_line(15000)
      assert(line, 'host not ready: ' .. tostring(err) .. ' ' .. host:stderr())
      note('host: ' .. line)
      socket = line:match('^ready unix:(%S+)$')
      if socket then break end
    end
    local conn = assert(sock.connect(socket))
    local id, events = 0, {}
    local function take(line)
      events[#events + 1] = line
      return json.decode(line)
    end
    local function call(method, params)
      id = id + 1
      assert(conn:send(json.encode({jsonrpc = '2.0', id = id, method = method, params = params or {}})))
      for _ = 1, 100000 do
        local line, err = conn:recv(60000)
        assert(line, method .. ': ' .. tostring(err))
        local m = take(line)
        if m.id == id and not m.method then
          note(method .. ' -> ' .. line:sub(1, 1500))
          return m.result, m.error
        end
      end
    end
    local function wait(pred, ms)
      local deadline = time.now() + ms / 1000
      for _ = 1, 100000 do
        local left = math.floor((deadline - time.now()) * 1000)
        if left <= 0 then return nil end
        local line = conn:recv(left)
        if not line then return nil end
        local m = take(line)
        if m.method == 'event' and pred(m.params) then return m.params end
      end
    end
    call('initialize', {protocol_version = 1, client_info = {name = 'payload-parity', version = '1'}})
    assert(conn:send('{"jsonrpc":"2.0","method":"initialized","params":{}}'))
    local r = call('session/create', {root = proj})
    local session = type(r.session) == 'table' and r.session.id or r.session
    arm.session = session
    call('session/subscribe', {session = session, after_seq = 0})
    for i, st in ipairs(case.steps) do
      if st.turn then
        local _, e = call('turn/start', {session = session, input = {text = st.turn, images = st.images}})
        if e then note('turn error ' .. json.encode(e)) end
        local done = wait(function(ev) return ev.session == session and ev.type == 'turn.completed' end, st.ms or TURN_MS)
        note('turn ' .. i .. ' completed: ' .. (done and json.encode(done):sub(1, 600) or 'TIMEOUT'))
      elseif st.start then
        local _, e = call('turn/start', {session = session, input = {text = st.start}})
        if e then note('turn error ' .. json.encode(e)) end
      elseif st.sleep then
        wait(function() return false end, st.sleep)
      elseif st.method then
        -- A copy per arm: the case table is shared by both arms, and '$S' is each arm's own session.
        local p = {}
        for k, v in pairs(st.params or {}) do p[k] = v == '$S' and session or v end
        local res, e = call(st.method, p)
        note(st.method .. ' ' .. json.encode(p) .. ' ' .. json.encode({result = res, error = e}):sub(1, 1500))
      end
    end
    fs.write(base .. '/events.jsonl', table.concat(events, '\n') .. '\n')
    conn:close()
  end)
  local requests = {}
  if listener then
    local lines = {}
    for _ = 1, 100000 do
      local line = listener:read_line(3000)
      if not line then break end
      lines[#lines + 1] = line
    end
    local head, body = {}, {}
    local in_body = false
    for _, l in ipairs(lines) do
      local t = l:gsub('\r$', '')
      if in_body then body[#body + 1] = t elseif t == '' then in_body = true else head[#head + 1] = t end
    end
    fs.write(base .. '/request.txt', table.concat(lines, '\n') .. '\n')
    if #head > 0 then requests[1] = {head = head, body = table.concat(body, '\n')} end
  elseif fake then
    -- The last answers end before turn.completed; wait until the record file stays the same for 1 s.
    local last, still = -1, 0
    for _ = 1, 100 do
      local n = #(fs.read(fake_out) or '')
      if n == last then still = still + 1 else still, last = 0, n end
      if still >= 10 then break end
      time.sleep(0.1)
    end
    fs.write(fake_out .. '.stop', '')
    fake:wait(5000)
    for line in (fs.read(fake_out) or ''):gmatch('[^\n]+') do
      local r = json.decode(line)
      requests[#requests + 1] = {head = r.head, body = r.body, answer = r.answer, want = r.want}
      note('request ' .. r.n .. ': answer ' .. r.answer .. ' want ' .. tostring(r.want))
    end
  else
    local text = fs.read(base .. '/requests.jsonl') or ''
    for line in text:gmatch('[^\n]+') do requests[#requests + 1] = {body = line} end
  end
  for n = #handles, 1, -1 do pcall(function() handles[n]:kill() end) end
  note(ok and 'DRIVER OK' or ('DRIVER FAIL ' .. tostring(why)))
  arm.literals = {{base, '<ARM>'}}
  if arm.session then table.insert(arm.literals, 1, {arm.session, '<SESSION>'}) end
  for n, nonce in ipairs(notice_nonces(requests)) do arm.literals[#arm.literals + 1] = {'#' .. nonce, '#<NONCE' .. n .. '>'} end
  for _, q in ipairs(requests) do
    q.raw_len = #q.body
    q.body = normalise(q.body, arm)
    if q.head then
      for n, h in ipairs(q.head) do q.head[n] = normalise(h, arm) end
    end
  end
  return requests, ok, why
end

local approved = json.decode(assert(fs.read(CASES .. '/approved.json'), 'no ' .. CASES .. '/approved.json'))

-- One case on both arms: its rows, counts and line go to OUT/NAME/result.json.
local function run_case(case)
  local port = 41000 + math.floor(time.now()) % 2000 * 2
  local got = {}
  for n, a in ipairs(ARMS) do
    local arm = {name = a.name, bin = a.bin}
    local reqs, ok, why = run_arm(case, arm, port + n - 1)
    if not ok then print(case.name .. ' ' .. a.name .. ' driver: ' .. tostring(why)) end
    got[n] = reqs
  end
  local ref, zig = got[1], got[2]
  local r = {rows = {}, compared = 0, same = 0, approved = 0, differs = 0, void = 0}
  -- The Anthropic fake fixes the answer of a connection before the request comes. When a request did not get the
  -- answer its content asks for (answer ~= want), or the two arms got different answers for request N, the histories
  -- differ for that reason alone: the case is void, never "differs".
  local function order(reqs)
    local s = {}
    for _, q in ipairs(reqs) do
      s[#s + 1] = tostring(q.answer) .. (q.answer == q.want and '' or ('(want ' .. tostring(q.want) .. ')'))
    end
    return table.concat(s, ',')
  end
  local function shifted()
    for _, reqs in ipairs({ref, zig}) do
      for _, q in ipairs(reqs) do
        if q.answer ~= q.want then return true end
      end
    end
    for i = 1, math.min(#ref, #zig) do
      if ref[i].answer ~= zig[i].answer then return true end
    end
    return false
  end
  if case.wire == 'anthropic' and shifted() then
    r.void, r.bad = 1, true
    r.rows[#r.rows + 1] = case.name .. ' | - | VOID | answer order | ' .. order(ref) .. ' | ' .. order(zig)
    r.line = case.name .. ' requests ref=' .. #ref .. ' zig=' .. #zig .. ' VOID answer order: ref ' .. order(ref)
      .. ' zig ' .. order(zig)
    write(OUT .. '/' .. case.name .. '/result.json', json.encode(r))
    return
  end
  local first
  if #ref ~= #zig then
    first = 'request count: reference ' .. #ref .. ', zig ' .. #zig
    r.rows[#r.rows + 1] = case.name .. ' | - | DIFFERS | request count | ' .. #ref .. ' | ' .. #zig
  end
  for i = 1, math.min(#ref, #zig) do
    local status, parts = compare(ref[i], zig[i], approved)
    r.compared = r.compared + 1
    if status == 'same' then r.same = r.same + 1
    elseif status == 'approved' then r.approved = r.approved + 1
    else r.differs = r.differs + 1 end
    r.rows[#r.rows + 1] = case.name .. ' | ' .. i .. ' | ' .. status .. ' | | |'
    for _, p in ipairs(parts) do
      r.rows[#r.rows + 1] = case.name .. ' | ' .. i .. ' | DIFFERS | ' .. p.name .. ' | `' .. p.ref .. '` | `' .. p.zig .. '`'
      first = first or ('request ' .. i .. ' ' .. p.name .. ': ref `' .. p.ref .. '` zig `' .. p.zig .. '`')
    end
  end
  r.bad = #ref == 0 or first ~= nil
  r.line = string.format('%s requests ref=%d zig=%d same=%d approved=%d differs=%d%s', case.name, #ref, #zig, r.same,
    r.approved, r.differs, first and (' first: ' .. first) or (#ref == 0 and ' no request' or ''))
  write(OUT .. '/' .. case.name .. '/result.json', json.encode(r))
end

local cases = {}
for _, f in ipairs(fs.list(CASES)) do
  if f:match('%.json$') and f ~= 'approved.json' then
    local case = json.decode(assert(fs.read(CASES .. '/' .. f)))
    cases[#cases + 1] = case
    if one == case.name then
      run_case(case)
      os.exit(0)
    end
  end
end
if one then fail(2, 'no case ' .. one) end
table.sort(cases, function(x, y) return x.name < y.name end)

-- Each case runs in its own script process: the script arena never frees, and a case stays far below its bound.
local report = {'# Payload parity', '', 'case | request | status | part | reference | zig', '---|---|---|---|---|---'}
local totals = {compared = 0, same = 0, approved = 0, differs = 0, void = 0}
local bad = false
for _, case in ipairs(cases) do
  if next(only) and not only[case.name] then goto next_case end
  do
    fs.remove_tree(OUT .. '/' .. case.name)
    local child = proc.run({ARMS[2].bin, 'script', arg[0], ARMS[1].bin, ARMS[2].bin, FAKE, OUT, '--case', case.name})
    io.write(child.stdout)
    local text = fs.read(OUT .. '/' .. case.name .. '/result.json')
    if not text then
      bad = true
      print(case.name .. ' no result: ' .. tostring(child.error) .. ' ' .. child.stderr)
      report[#report + 1] = case.name .. ' | - | FAILED | ' .. tostring(child.error) .. ' | |'
    else
      local r = json.decode(text)
      print(r.line)
      for _, row in ipairs(r.rows) do report[#report + 1] = row end
      for k in pairs(totals) do totals[k] = totals[k] + r[k] end
      bad = bad or r.bad
    end
  end
  ::next_case::
end
report[#report + 1] = ''
report[#report + 1] = string.format('compared %d, same %d, approved %d, differs %d, void cases %d', totals.compared,
  totals.same, totals.approved, totals.differs, totals.void)
fs.write(OUT .. '/report.md', table.concat(report, '\n') .. '\n')
print(report[#report])
os.exit(bad and 1 or 0)
