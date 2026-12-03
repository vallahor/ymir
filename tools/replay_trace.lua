-- Replay trace: one recorded task session replayed on the reference server and on this server
-- through the Anthropic fake, with the tool result, the wire events and the call times of each call
-- compared.
--
--   ymir-server script tools/replay_trace.lua REF_BIN ZIG_BIN FAKE_PROVIDER MESSAGES_JSONL
--     BASE_REPO OUT [ZIG_BIN_2] [--reps N] [--probe DIR] [--turn-s S]
--
-- MESSAGES_JSONL is a recorded session (one message per line: role user | assistant | toolResult).
-- The first user message is the turn text. Request K of a replay gets assistant message K (its
-- thinking, text and tool call) from tools/payload_anthropic_fake.lua in lazy mode, so every arm
-- runs the same scripts in the same order. The arms run one at a time, each on its own `cp -cR`
-- clone of BASE_REPO with a private HOME and state under --probe (default
-- $HOME/.cache/ymir-gate/probe-replay), as a host with the settings of the task bench: tools
-- codemode, mode full, sandbox off, thinking high, effort_escalate off, the odin compiler and
-- /opt/homebrew/bin on PATH, YMIR_FFF_LIB from the caller, no TMPDIR (test.sh of the bench
-- repository refuses one outside /tmp and makes its own). The clone is deleted after each replay.
-- FAKE_PROVIDER is not used: the chat fake answers by rules, not by the order of the requests; it
-- stays in the argument list of tools/payload_parity.zig. No replay starts while
-- /Users/vallahor/projects/ymir/.ymir/local/runs/bench-active exists.
--
-- Per call K and arm: the tool result text that the arm sends in the request after call K (the text
-- of its tool_result blocks; other text blocks of that message are kept apart as "extra"), the
-- types of the wire events that name the call, and the call_stats row of that request
-- (YMIR_RUN_STATS: tool_ms, after_ms, post_ms, ymir_ms). Per replay: the wall from turn/start to
-- turn.completed and the load (uptime) at the start. Texts are compared after the normalisation of
-- tools/payload_parity.zig (the arm folder, the session id, ids, dates, ports, elapsed times
-- "[exit 0 · 21 ms]", the arm's notice nonces) and these masks of the replay route only:
--   clock times "at 10:22:33" -> "at <TIME>", "<DATE>T10:22:33.000Z" -> "<DATE>T<TIME>"; a file
--              position stays: "src/a.zig:12:34" and "a.c(583:12)" are not clock times
--   durations  "odin: 2 folders in 0.2 s" -> "in <DUR>", also "21 ms"
--   pids       "pid 4711" -> "pid <PID>"
--   evidence   "Evidence s1-lo (src/runner)" -> "Evidence s<EV> (src/runner)": the scout id
--              changes between two replays of the same binary
--   scout ids  "scout:08511a11-5da4-42c0-8842-bf14029b1d64:2" -> "scout:<UUID>:2": a new random
--              id in each replay of the same binary
--   nav hints  contiguous runs of "[in Name first-last]" lines are sorted in place: the reference
--              binary emits parallel read navigation hints in non-deterministic order across reps
--              (the line content and count stay unchanged; non-hint lines keep their order)
-- A replay is void when a request did not get the answer its content asks for, or when a recorded
-- body is shorter than its Content-Length. The replay of rep 1 of each arm is compared with the
-- other arms and with the recorded result of the session file; reps 2 and up are compared with rep
-- 1 of the same arm (a change there is not deterministic). OUT gets report.md, the normalised texts
-- of each call (texts/ARM-K.txt, texts/rec-K.txt) and one folder per replay (result.json,
-- events.jsonl, stats.jsonl, the requests of rep 1).
--
-- When the host of an arm sends the status.updated event "the session runner exited" (data
-- x-ymir/exit {code, signal}), that replay stops at once: its calls without a result are marked
-- "runner exited (code N, signal M)" in the report, counted apart from "differs", and the other
-- arms and reps go on. The replay folder keeps host.stderr and the *.log files of the arm's state
-- (logs/). The tool exits 3 when a runner exited in any replay, else 0.

local ACTIVE = '/Users/vallahor/projects/ymir/.ymir/local/runs/bench-active'
local MIN_FREE_GIB = 14
local CELL = 120

local function fail(code, text)
  io.stderr:write('replay_trace: ' .. text .. '\n')
  os.exit(code)
end

local pos, opt = {}, {reps = '3', ['turn-s'] = '1800'}
do
  local i = 1
  while arg[i] do
    local a = arg[i]
    if a == '--replay' then
      opt.replay, opt.rep = arg[i + 1], arg[i + 2]
      i = i + 3
    elseif a:sub(1, 2) == '--' then
      opt[a:sub(3)] = arg[i + 1]
      i = i + 2
    else
      pos[#pos + 1] = a
      i = i + 1
    end
  end
end
if not pos[6] then
  fail(2, 'usage: replay_trace.lua REF_BIN ZIG_BIN FAKE_PROVIDER MESSAGES_JSONL BASE_REPO OUT '
    .. '[ZIG_BIN_2]'
    .. ' [--reps N] [--probe DIR] [--turn-s S]')
end
local MESSAGES, BASE_REPO, OUT = pos[4], pos[5], pos[6]
local ARMS = {{name = 'ref', bin = pos[1]}, {name = 'zig', bin = pos[2]}}
if pos[7] then ARMS[3] = {name = 'zig2', bin = pos[7]} end
local REPS = tonumber(opt.reps)
local PROBE = opt.probe or ((env.get('HOME') or '') .. '/.cache/ymir-gate/probe-replay')

local function run(argv, opts)
  local r = proc.run(argv, opts)
  if not r.ok then fail(1, table.concat(argv, ' ') .. ': ' .. tostring(r.error) .. ' '
    .. tostring(r.stderr)) end
  return r
end

local function write(path, text)
  run({'/bin/mkdir', '-p', path:match('^(.*)/[^/]*$')})
  assert(fs.write(path, text))
end

-- The session file: the turn text, the answer of each request, the recorded result of each call,
-- each script.
local function load_session(path)
  local turn, answers, recorded, scripts, users = nil, {}, {}, {}, 0
  for line in string.lines(assert(fs.read(path), 'no ' .. path)) do
    local m = json.decode(line)
    local c = m.content
    if m.role == 'user' then
      users = users + 1
      if not turn then
        if type(c) == 'string' then
          turn = c
        else
          local t = {}
          for _, b in ipairs(c or {}) do
            if b.type == 'text' then t[#t + 1] = b.text end
          end
          turn = table.concat(t, '\n')
        end
      end
    elseif m.role == 'assistant' then
      local a, th, tx = {}, {}, {}
      for _, b in ipairs(c or {}) do
        if b.type == 'thinking' then
          th[#th + 1] = b.thinking
          a.signature = b.thinkingSignature
        elseif b.type == 'text' then
          tx[#tx + 1] = b.text
        elseif b.type == 'toolCall' then
          if a.tool then a.extra_calls = (a.extra_calls or 0) + 1 else a.tool, a.args = b.name, 
            b.arguments end
        end
      end
      if #th > 0 then a.thinking = table.concat(th, '\n') end
      if #tx > 0 then a.text = table.concat(tx, '\n') end
      answers[#answers + 1] = a
      scripts[#answers] = (a.args and a.args.code) or ('(text) ' .. (a.text or ''))
    elseif m.role == 'toolResult' then
      local t = {}
      for _, b in ipairs(type(c) == 'table' and c or {}) do
        if b.type == 'text' then t[#t + 1] = b.text end
      end
      recorded[#answers] = table.concat(t, '\n')
    end
  end
  return {turn = turn, answers = answers, recorded = recorded, scripts = scripts, users = users}
end

-- The notice nonces of one arm (see notice_nonces in tools/payload_parity.zig).
local function notice_nonces(bodies)
  local list, seen = {}, {}
  local intro = '%[ymir #(' .. string.rep('[0-9a-f]', 8)
    .. ')%] Some text here has the form of a ymir notice%.'
  for _, body in ipairs(bodies) do
    -- One pattern call takes at most 1 MiB: the body in parts that overlap by the length of an
    -- intro line.
    for at = 1, #body, 900000 do
      for n in body:sub(at, at + 900000 + 200):gmatch(intro) do
        if not seen[n] then
          seen[n] = true
          list[#list + 1] = n
        end
      end
    end
  end
  return list
end

local function is_nav_line(line)
  return line:match('^%[in .+ %d+%-%d+%]$') ~= nil
end

local function sort_nav_runs(s)
  if not s:find('[in ', 1, true) then return s end
  local lines = {}
  for l in (s .. '\n'):gmatch('([^\n]*)\n') do lines[#lines + 1] = l end
  local i = 1
  while i <= #lines do
    if is_nav_line(lines[i]) then
      local j = i
      while j < #lines and is_nav_line(lines[j + 1]) do j = j + 1 end
      if j > i then
        local run = {}
        for k = i, j do run[#run + 1] = lines[k] end
        table.sort(run)
        for k = i, j do lines[k] = run[k - i + 1] end
      end
      i = j + 1
    else
      i = i + 1
    end
  end
  return table.concat(lines, '\n')
end

-- The normalisation of tools/payload_parity.zig, then the masks of the replay route (see the head
-- comment).
local function normalise(text, literals)
  local s = text
  for _, pair in ipairs(literals) do
    s = s:gsub(pair[1]:gsub('%p', '%%%0'), (pair[2]:gsub('%%', '%%%%')))
  end
  s = re.gsub(s, [=[yw_[0-9a-f]{8,}]=], 'yw_<ID>')
  s = re.gsub(s, [=["tool_call_id":"[^"]*"]=], '"tool_call_id":"<CALL>"')
  s = re.gsub(s, [=["id":"[^"]*"]=], '"id":"<CALL>"')
  s = re.gsub(s, [=[\d{4}-\d{2}-\d{2}]=], '<DATE>')
  local clock = [=[((?:[01]?\d|2[0-3]):[0-5]\d(?::[0-5]\d(?:\.\d+)?)?)(?:Z|\b)]=]
  s = re.gsub(s, [=[(?m)(^|[^\w:(./]|>T)]=] .. clock, '%1<TIME>')
  s = re.gsub(s, [=[(127\.0\.0\.1|localhost):\d+]=], '127.0.0.1:<PORT>')
  s = re.gsub(s, [=[\b\d+(\.\d+)? ?(ms|s)\]]=], '<ELAPSED>]')
  s = re.gsub(s, [=[\b\d+(\.\d+)? ?(ms|s)\b]=], '<DUR>')
  s = re.gsub(s, [=[\bpid[ =:]?\d+]=], 'pid <PID>')
  s = re.gsub(s, [=[\bs\d+-[a-z0-9]{2}\b]=], 's<EV>')
  local uuid = [=[[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}]=]
  s = re.gsub(s, 'scout:' .. uuid, 'scout:<UUID>')
  s = sort_nav_runs(s)
  return s
end

local function wait_free()
  for _ = 1, 100000 do
    if not fs.exists(ACTIVE) then break end
    print('bench-active exists; waiting')
    time.sleep(30)
  end
  local df = run({'/bin/df', '-g', env.get('HOME')}).stdout
  local free = tonumber(df:match('\n%S+%s+%d+%s+%d+%s+(%d+)'))
  if free and free < MIN_FREE_GIB then fail(1, 'disk: ' .. free .. ' GiB free, under '
    .. MIN_FREE_GIB) end
end

local ANTHROPIC_MODEL = 'anthropic/claude-opus-5-5'
local PLUGIN_ID = 'local-anthropic'

local function plugin_source(base)
  local register = json.encode({{kind = 'provider', id = 'anthropic', wire = 'anthropic', 
    base = base, override = true,
    key_env = 'ANTHROPIC_API_KEY', models = {{id = 'claude-opus-5-5', name = 'Claude Opus 5.5', 
      window = 1000000}}}})
  return 'return function(operation, input)\n  if operation == "register" then return [==['
    .. register
    .. ']==] end\n  return input\nend\n'
end

-- One replay of one arm, in its own script process: writes OUT/ARM-REP/result.json.
local function replay(arm, rep, port)
  local session_file = load_session(MESSAGES)
  local base = PROBE .. '/' .. arm.name .. '-' .. rep
  local out = OUT .. '/' .. arm.name .. '-' .. rep
  run({'/bin/rm', '-rf', base, out})
  local proj, state, home = base .. '/repo', base .. '/state', base .. '/home'
  run({'/bin/mkdir', '-p', home, state .. '/run/host', out})
  run({'/bin/chmod', '700', state .. '/run', state .. '/run/host'})
  run({'/bin/cp', '-cR', BASE_REPO, proj})
  write(state .. '/settings.json', json.encode({model = ANTHROPIC_MODEL, thinking = 'high', 
    tools_mode = 'codemode',
    sandbox = 'off', mode = 'full', effort_escalate = 'off'}))
  local odin = run({'/bin/sh', '-c', 'command -v odin'}).stdout:gsub('%s+$', '')
  local odin_dir = odin:match('^(.*)/[^/]*$') or fail(1, 'no odin on PATH')
  local is_ref = arm.name == 'ref'
  local envs = {'/usr/bin/env', '-i', 'HOME=' .. home, 'YMIR_STATE_DIR=' .. state,
    'PATH=' .. odin_dir .. ':/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin', 
      'LANG=en_US.UTF-8',
    'USER=' .. (env.get('USER') or 'replay'), 'YMIR_TOOLS=codemode',
    'YMIR_RUN_STATS=' .. out .. '/stats.jsonl'}
  if env.get('YMIR_FFF_LIB') then envs[#envs + 1] = 'YMIR_FFF_LIB=' .. env.get('YMIR_FFF_LIB') end
  if is_ref then envs[#envs + 1] = 'YMIR_STATE_DB=' .. json.encode({db = state .. '/ymir.db'}) end
  local function with_env(list)
    local argv = {}
    for _, v in ipairs(envs) do argv[#argv + 1] = v end
    for _, v in ipairs(list) do argv[#argv + 1] = v end
    return argv
  end
  local pdir = base .. '/plugin/' .. PLUGIN_ID
  write(pdir .. '/plugin.json', json.encode({id = PLUGIN_ID, version = '0.1.0', contract = 1, 
    experimental = true,
    runtime = 'lua', roles = 'both', entry = 'plugin.lua'}))
  write(pdir .. '/plugin.lua', plugin_source('http://127.0.0.1:' .. port .. (is_ref
    and '/v1/messages' or '/v1')))
  local flags = is_ref and {'--project', proj} or {'--root', proj, '--state', state}
  for _, action in ipairs({{'install', pdir}, {'trust', PLUGIN_ID}, {'enable', PLUGIN_ID}}) do
    local list = {arm.bin, 'plugin', action[1], action[2]}
    for _, v in ipairs(flags) do list[#list + 1] = v end
    run(with_env(list), {cwd = proj})
  end
  -- The fake finds the main session by its first message; the encoded content escapes newlines and
  -- quotes.
  local main = (session_file.turn or ''):match('^[^\n"\\]*'):sub(1, 60)
  local fake_out = out .. '/requests.jsonl'
  write(out .. '/answers.json', json.encode({answers = session_file.answers, text = 'TURN-DONE', 
    main = main,
    lazy = true}))
  local load = run({'/usr/bin/uptime'}).stdout:gsub('%s+$', '')
  local handles, events = {}, {}
  local result = {arm = arm.name, rep = rep, load = load, calls = {}}
  local ok, why = pcall(function()
    local fake = assert(proc.spawn({ARMS[2].bin, 'script',
      (arg[0]:gsub('replay_trace%.lua$', 'payload_anthropic_fake.lua')), tostring(port), out
        .. '/answers.json',
      fake_out}))
    handles[#handles + 1] = fake
    for _ = 1, 100 do
      if fs.exists(fake_out .. '.ready') then break end
      time.sleep(0.1)
    end
    assert(fs.exists(fake_out .. '.ready'), 'the Anthropic fake did not start: ' .. fake:stderr())
    local argv = with_env({'ANTHROPIC_API_KEY=fake-key', 'YMIR_MODEL=' .. ANTHROPIC_MODEL,
      'YMIR_TRUST_ROOTS=' .. proj, arm.bin})
    if is_ref then
      argv[#argv + 1] = '--trust'
      argv[#argv + 1] = proj
    end
    for _, v in ipairs({'--host', '--listen', 'unix:' .. base .. '/sock', '--project', proj, 
      '--state', state}) do
      argv[#argv + 1] = v
    end
    local host = assert(proc.spawn(argv, {cwd = proj}))
    handles[#handles + 1] = host
    local socket
    for _ = 1, 50 do
      local line, err = host:read_line(15000)
      assert(line, 'host not ready: ' .. tostring(err) .. ' ' .. host:stderr())
      socket = line:match('^ready unix:(%S+)$')
      if socket then break end
    end
    local conn = assert(sock.connect(socket))
    local id = 0
    local function call(method, params)
      id = id + 1
      assert(conn:send(json.encode({jsonrpc = '2.0', id = id, method = method, params = params
        or {}})))
      for _ = 1, 100000 do
        local line, err = conn:recv(60000)
        assert(line, method .. ': ' .. tostring(err))
        events[#events + 1] = line
        local m = json.decode(line)
        if m.id == id and not m.method then return m.result, m.error end
      end
    end
    call('initialize', {protocol_version = 1, client_info = {name = 'replay-trace', version = '1'}})
    assert(conn:send('{"jsonrpc":"2.0","method":"initialized","params":{}}'))
    local r = call('session/create', {root = proj})
    local session = type(r.session) == 'table' and r.session.id or r.session
    result.session = session
    call('session/subscribe', {session = session, after_seq = 0})
    local t0 = time.now()
    local _, e = call('turn/start', {session = session, input = {text = session_file.turn}})
    if e then result.turn_error = json.encode(e) end
    local deadline = t0 + tonumber(opt['turn-s'])
    for _ = 1, 1000000 do
      local left = math.floor((deadline - time.now()) * 1000)
      if left <= 0 then break end
      local line = conn:recv(left)
      if not line then break end
      events[#events + 1] = line
      local m = json.decode(line)
      if m.method == 'event' and m.params.session == session
          and (m.params.type == 'turn.completed' or m.params.type == 'turn.failed') then
        result.end_event = m.params.type
        break
      end
      local d = m.method == 'event' and m.params.session == session
        and m.params.type == 'status.updated' and type(m.params.data) == 'table'
        and m.params.data['x-ymir/exit']
      if type(d) == 'table' then
        result.runner_exit = {code = d.code, signal = d.signal, at = m.params.at}
        result.end_event = 'runner exited'
        break
      end
    end
    result.wall_s = time.now() - t0
    conn:close()
  end)
  result.ok, result.why = ok, ok and nil or tostring(why)
  -- The last request ends before turn.completed; wait until the record file stays the same for 1 s.
  local last, still = -1, 0
  for _ = 1, 100 do
    local n = #(fs.read(fake_out) or '')
    if n == last then still = still + 1 else still, last = 0, n end
    if still >= 10 then break end
    time.sleep(0.1)
  end
  fs.write(fake_out .. '.stop', '')
  if handles[1] then handles[1]:wait(5000) end
  for n = #handles, 1, -1 do pcall(function() handles[n]:kill() end) end
  proc.run({'/usr/bin/pkill', '-f', base .. '/'})
  proc.run({'/usr/bin/pkill', '-f', fake_out})
  -- Keep the host's stderr and the logs of the arm's state before the clone is deleted.
  if handles[2] then
    local okh, text = pcall(function() return handles[2]:stderr() end)
    if okh and text then fs.write(out .. '/host.stderr', text) end
  end
  local logs = proc.run({'/usr/bin/find', base, '-name', '*.log', '-not', '-path',
    proj .. '/*'})
  for path in string.lines(logs.stdout or '') do
    if path ~= '' then
      write(out .. '/logs/' .. path:sub(#base + 2):gsub('/', '_'), fs.read(path) or '')
    end
  end
  fs.write(out .. '/events.jsonl', table.concat(events, '\n') .. '\n')
  -- Each main-session request with K assistant messages carries the result of call K.
  local reqs, bodies, order, void = {}, {}, {}, false
  for line in string.lines(fs.read(fake_out) or '') do
    local q = json.decode(line)
    reqs[#reqs + 1] = q
    bodies[#bodies + 1] = q.body
    order[#order + 1] = tostring(q.answer) .. (q.answer == q.want and '' or ('(want '
      .. tostring(q.want) .. ')'))
    if q.answer ~= q.want then void = true end
    local length
    for _, h in ipairs(q.head or {}) do
      length = length or tonumber(h:match('^[Cc]ontent%-[Ll]ength: *(%d+)'))
    end
    if length and length ~= #q.body then
      void = true
      order[#order] = order[#order] .. '(body ' .. #q.body .. ' of ' .. length .. ')'
    end
  end
  result.requests, result.order, result.void = #reqs, table.concat(order, ','), void
  local literals = {{base, '<ARM>'}}
  if result.session then table.insert(literals, 1, {result.session, '<SESSION>'}) end
  for n, nonce in ipairs(notice_nonces(bodies)) do literals[#literals + 1] = {'#' .. nonce, 
    '#<NONCE' .. n .. '>'} end
  local got = {}
  for _, q in ipairs(reqs) do
    local okb, b = pcall(json.decode, q.body)
    if okb and type(b) == 'table' and type(b.messages) == 'table' and q.want ~= 0 then
      local k = 0
      for _, m in ipairs(b.messages) do
        if m.role == 'assistant' then k = k + 1 end
      end
      local last_msg = b.messages[#b.messages]
      if k > 0 and last_msg and last_msg.role == 'user' and type(last_msg.content) == 'table' then
        local t, x = {}, {}
        for _, blk in ipairs(last_msg.content) do
          if blk.type == 'tool_result' then
            if type(blk.content) == 'string' then
              t[#t + 1] = blk.content
            else
              for _, c in ipairs(blk.content or {}) do
                if c.type == 'text' then t[#t + 1] = c.text end
              end
            end
          elseif blk.type == 'text' then
            x[#x + 1] = blk.text
          end
        end
        got[k] = {result = table.concat(t, '\n'), extra = table.concat(x, '\n')}
      end
    end
  end
  -- call_stats row N is request N + 1 (0-based); its tool_ms is the tool of call N.
  local stats = {}
  for line in string.lines(fs.read(out .. '/stats.jsonl') or '') do
    local okj, s = pcall(json.decode, line)
    if okj and type(s) == 'table' and s.type == 'call_stats' and s.n
      and stats[s.n] == nil then stats[s.n] = s end
  end
  for k = 1, #session_file.answers do
    local g = got[k]
    local types = {}
    for _, line in ipairs(events) do
      if line:find('"toolu_' .. k .. '"', 1, true) then
        local okj, m = pcall(json.decode, line)
        if okj and m.params and m.params.type then types[#types + 1] = m.params.type end
      end
    end
    local s = stats[k] or {}
    local ex = result.runner_exit
    result.calls[k] = {
      exited = (ex and not g) and string.format('runner exited (code %s, signal %s)',
        tostring(ex.code), tostring(ex.signal)) or nil,
      result = g and normalise(g.result, literals) or '(no result)',
      extra = g and normalise(g.extra, literals) or '',
      events = table.concat(types, ','),
      tool_ms = s.tool_ms or -1, after_ms = s.after_ms or -1, post_ms = s.post_ms or -1, 
        ymir_ms = s.ymir_ms or -1,
    }
  end
  write(out .. '/result.json', json.encode(result))
  if tonumber(rep) > 1 then run({'/bin/rm', '-f', fake_out}) end
  run({'/bin/rm', '-rf', base})
end

if opt.replay then
  for n, a in ipairs(ARMS) do
    if a.name == opt.replay then
      replay(a, opt.rep, 45000 + math.floor(time.now()) % 1000 * 4 + n)
      os.exit(0)
    end
  end
  fail(2, 'no arm ' .. opt.replay)
end

-- The parent: each replay in its own script process, one arm at a time.
local session_file = load_session(MESSAGES)
run({'/bin/mkdir', '-p', OUT .. '/texts', PROBE})
local results = {}
local runner_exits = 0
for rep = 1, REPS do
  for _, a in ipairs(ARMS) do
    wait_free()
    local argv = {ARMS[2].bin, 'script', arg[0]}
    for _, v in ipairs(pos) do argv[#argv + 1] = v end
    for _, v in ipairs({'--probe', PROBE, '--turn-s', opt['turn-s'], '--replay', a.name, 
      tostring(rep)}) do
      argv[#argv + 1] = v
    end
    local child = proc.run(argv)
    local text = fs.read(OUT .. '/' .. a.name .. '-' .. rep .. '/result.json')
    if not text then fail(1, a.name .. ' rep ' .. rep .. ': no result: '
      .. tostring(child.stderr)) end
    local r = json.decode(text)
    results[a.name .. rep] = r
    if r.runner_exit then
      runner_exits = runner_exits + 1
      print(string.format('%s rep %d: runner exited (code %s, signal %s) at %s', a.name, rep,
        tostring(r.runner_exit.code), tostring(r.runner_exit.signal), tostring(r.runner_exit.at)))
    end
    print(string.format('%s rep %d: %s requests %d wall %.1f s void %s %s', a.name, rep, 
      tostring(r.end_event),
      r.requests, r.wall_s or -1, tostring(r.void), r.ok and '' or r.why))
  end
end

local function lines_of(s)
  local t = {}
  for l in (s .. '\n'):gmatch('([^\n]*)\n') do t[#t + 1] = l end
  return t
end

local function first_line_diff(a, b)
  local la, lb = lines_of(a), lines_of(b)
  for i = 1, math.max(#la, #lb) do
    if la[i] ~= lb[i] then return i, la[i] or '(none)', lb[i] or '(none)' end
  end
end

local function cell(s)
  return '`' .. (s:sub(1, CELL):gsub('\r', '\\r'):gsub('\n', '\\n'):gsub('|', '\\|'):gsub('`', 
    "'")) .. '`'
end

local recorded = {}
for k = 1, #session_file.answers do
  recorded[k] = session_file.recorded[k] and normalise(session_file.recorded[k], {})
    or '(no result)'
  fs.write(OUT .. '/texts/rec-' .. k .. '.txt', recorded[k])
end

local names = {}
for _, a in ipairs(ARMS) do names[#names + 1] = a.name end
local report = {'# Replay trace', '', 'session: ' .. MESSAGES, 'requests answered: '
  .. #session_file.answers
  .. ', user messages in the file: ' .. session_file.users, ''}
report[#report + 1] = 'n | script | bytes rec/' .. table.concat(names, '/')
  .. ' | rec=ref | rec=zig | ref=zig'
  .. (ARMS[3] and ' | ref=zig2' or '') .. ' | first differing line ref / zig | tool ms '
    .. table.concat(names, '/')
  .. ' | events ref=zig'
report[#report + 1] = string.rep('---|', 8 + (ARMS[3] and 1 or 0)) .. '---'
local totals = {rec_ref = 0, rec_zig = 0, ref_zig = 0, ref_zig2 = 0, calls = 0, exited = 0}
for k = 1, #session_file.answers do
  local c = {}
  for _, a in ipairs(ARMS) do
    c[a.name] = results[a.name .. 1].calls[k]
    fs.write(OUT .. '/texts/' .. a.name .. '-' .. k .. '.txt', c[a.name].result)
  end
  if recorded[k] == '(no result)' and c.ref.result == '(no result)'
    and c.zig.result == '(no result)' then
    goto next_call
  end
  totals.calls = totals.calls + 1
  do
    local ex
    for _, a in ipairs(ARMS) do ex = ex or c[a.name].exited end
    if ex then totals.exited = totals.exited + 1 end
    -- An arm whose runner exited before call k has no text to compare: the cell says so.
    local function same(x, y, key, cx, cy)
      local why = (cx and cx.exited) or (cy and cy.exited)
      if why then return why end
      if x == y then
        totals[key] = totals[key] + 1
        return 'same'
      end
      return 'differs'
    end
    local bytes = {#recorded[k]}
    local ms = {}
    for _, a in ipairs(ARMS) do
      bytes[#bytes + 1] = #c[a.name].result
      ms[#ms + 1] = string.format('%.0f', c[a.name].tool_ms)
    end
    local diff = ''
    local i, x, y = first_line_diff(c.ref.result, c.zig.result)
    if i then diff = 'line ' .. i .. ': ' .. cell(x) .. ' / ' .. cell(y) end
    local row = {tostring(k), cell(session_file.scripts[k]:sub(1, 80)), table.concat(bytes, '/'),
      same(recorded[k], c.ref.result, 'rec_ref', nil, c.ref),
      same(recorded[k], c.zig.result, 'rec_zig', nil, c.zig),
      same(c.ref.result, c.zig.result, 'ref_zig', c.ref, c.zig)}
    if ARMS[3] then
      row[#row + 1] = same(c.ref.result, c.zig2.result, 'ref_zig2', c.ref, c.zig2)
    end
    row[#row + 1] = diff
    row[#row + 1] = table.concat(ms, '/')
    row[#row + 1] = c.ref.events == c.zig.events and 'same' or ('differs: ' .. cell(c.ref.events)
      .. ' / '
      .. cell(c.zig.events))
    report[#report + 1] = table.concat(row, ' | ')
  end
  ::next_call::
end
local total_line = string.format('calls %d: rec=ref same %d, rec=zig same %d, ref=zig same %d%s', 
  totals.calls,
  totals.rec_ref, totals.rec_zig, totals.ref_zig, ARMS[3] and (', ref=zig2 same '
    .. totals.ref_zig2) or '')
  .. (totals.exited > 0 and (', runner exited in ' .. totals.exited) or '')
report[#report + 1] = ''
report[#report + 1] = total_line

-- Reps 2 and up against rep 1 of the same arm.
report[#report + 1] = ''
report[#report + 1] = '## Reps against rep 1 (not deterministic when a call changes)'
for _, a in ipairs(ARMS) do
  for rep = 2, REPS do
    local changed = {}
    for k = 1, #session_file.answers do
      local now, first = results[a.name .. rep].calls[k], results[a.name .. 1].calls[k]
      if now.exited or first.exited then
        changed[#changed + 1] = k .. ' (' .. (now.exited or first.exited) .. ')'
      elseif now.result ~= first.result then
        changed[#changed + 1] = tostring(k)
      end
    end
    report[#report + 1] = '- ' .. a.name .. ' rep ' .. rep .. ': ' .. (#changed == 0 and 'same' or
      ('calls ' .. table.concat(changed, ',') .. ' differ'))
  end
end

-- Times: median and min over the reps; the ratios against the reference median.
local function sum(r, key)
  local s = 0
  for _, cl in ipairs(r.calls) do
    if cl[key] and cl[key] > 0 then s = s + cl[key] end
  end
  return s
end
local function med_min(list)
  local t = {}
  for _, v in ipairs(list) do t[#t + 1] = v end
  table.sort(t)
  local n = #t
  local med = n % 2 == 1 and t[(n + 1) // 2] or (t[n // 2] + t[n // 2 + 1]) / 2
  return med, t[1]
end
report[#report + 1] = ''
report[#report + 1] = '## Times (' .. REPS
  .. ' replays per arm, one arm at a time; under the load below)'
report[#report + 1] = ''
report[#report + 1] = 'measure | ' .. table.concat(names, ' median/min | ')
  .. ' median/min | ratios to ref'
report[#report + 1] = string.rep('---|', #ARMS + 1) .. '---'
local measures = {{'wall s', function(r) return r.wall_s or -1 end}}
for _, key in ipairs({'tool_ms', 'after_ms', 'post_ms', 'ymir_ms'}) do
  measures[#measures + 1] = {'sum ' .. key, function(r) return sum(r, key) end}
end
for _, m in ipairs(measures) do
  local cells, meds = {}, {}
  for _, a in ipairs(ARMS) do
    local list = {}
    for rep = 1, REPS do list[#list + 1] = m[2](results[a.name .. rep]) end
    local med, mn = med_min(list)
    meds[#meds + 1] = med
    cells[#cells + 1] = string.format('%.1f / %.1f', med, mn)
  end
  local ratios = {}
  for n = 2, #meds do
    ratios[#ratios + 1] = string.format('%s %.2f', names[n], meds[1] > 0 and meds[n] / meds[1] or 0)
  end
  report[#report + 1] = m[1] .. ' | ' .. table.concat(cells, ' | ') .. ' | '
    .. table.concat(ratios, ', ')
end
report[#report + 1] = ''
report[#report + 1] = 'replay | end | requests | answer order | void | wall s | load'
report[#report + 1] = '---|---|---|---|---|---|---'
for rep = 1, REPS do
  for _, a in ipairs(ARMS) do
    local r = results[a.name .. rep]
    report[#report + 1] = string.format('%s-%d | %s | %d | %s | %s | %.1f | %s', a.name, rep, 
      tostring(r.end_event),
      r.requests, r.order, tostring(r.void), r.wall_s or -1, r.load)
  end
end
fs.write(OUT .. '/report.md', table.concat(report, '\n') .. '\n')
print(total_line)
print('report: ' .. OUT .. '/report.md')
if runner_exits > 0 then os.exit(3) end
