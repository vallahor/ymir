-- macOS: ymir-server script tools/bench.lua ZIG ODIN FAKE FIXTURE_GEN [pairs [ZIG_GUI ODIN_GUI ZIG_TUI]]
-- FAKE is tools/fake_provider from the Odin tree; FIXTURE_GEN is tools/server_bench.
-- Output: one JSON record per run, with independent guarded roots and a load receipt.
local zig, odin, fake_bin, fixture_bin = arg[1], arg[2], arg[3], arg[4]
local pairs_n = tonumber(arg[5] or '5')
local zig_gui, odin_gui, zig_tui = arg[6], arg[7], arg[8]
assert(zig and odin and fake_bin and fixture_bin and not arg[9]
  and ((not zig_gui and not odin_gui and not zig_tui) or (zig_gui and odin_gui and zig_tui)),
  'usage: bench.lua ZIG ODIN FAKE FIXTURE_GEN [pairs [ZIG_GUI ODIN_GUI ZIG_TUI]]')
for _, bin in ipairs({zig, odin, fake_bin, fixture_bin, zig_gui, odin_gui, zig_tui}) do
  assert(bin:sub(1,1) == '/' and fs.exists(bin), 'need an absolute binary path: '..bin)
end
assert(pairs_n and pairs_n % 1 == 0 and pairs_n >= 1 and pairs_n <= 20)
local harness = assert(safe_root.harness())
local minimal = {'/usr/bin/env', '-i', 'PATH=/usr/bin:/bin'}
local function checked(argv, options)
  local r = proc.run(argv, options or {timeout=15})
  assert(r.ok, table.concat(argv, ' ')..': '..tostring(r.error)..' '..(r.stderr or ''))
  return r.stdout
end
-- Lua expands table.unpack only as the last list expression.
local function bare(...)
  local argv = {table.unpack(minimal)}
  for _, word in ipairs({...}) do argv[#argv+1] = word end
  return argv
end
local function load_avg()
  local values = {}
  for v in checked(bare('/usr/sbin/sysctl', '-n', 'vm.loadavg')):gmatch('%d+%.%d+') do
    values[#values+1] = tonumber(v)
  end
  assert(#values == 3, 'missing load averages')
  return values
end
local function now() return time.clock() end
local function ms(start) return (now() - start) * 1000 end
local function session_of(r) return type(r.session) == 'table' and r.session.id or r.session end
local bench_code = [[
for i = 1, 20 do
  local s = tools.read{path='bench.txt'}
  assert(type(s) == 'string' and s:find('isolated benchmark read fixture', 1, true), 'read '..i)
end
text('BENCH-READS-OK')
]]

local function run(arm, bin, sample)
  local created = assert(checked(bare('/usr/bin/mktemp', '-d', '/tmp/yh.XXXXXXXX'))
    :match('^(/tmp/yh%.%w%w%w%w%w%w%w%w)\n$'))
  local root = '/private'..created
  local home, tmp, state, project = root..'/h', root..'/t', root..'/s', root..'/p'
  local listen = state..'/run/host'
  local zig_socket = listen..'/server.sock'
  local rules, request_log, file = root..'/rules', root..'/requests', project..'/bench.txt'
  local stats, gui_script = root..'/stats.jsonl', root..'/gui.txt'
  local handles, conn, host = {}, nil, nil
  local row = {arm=arm, sample=sample, values={}}
  local v = row.values
  local function guard(repo, ...)
    assert(safe_root.check(root, repo, home, tmp, state, project, listen, zig_socket, ...))
  end
  local function clean(...)
    return bare('GIT_CONFIG_NOSYSTEM=1', 'HOME='..home, 'TMPDIR='..tmp,
      'YMIR_STATE_DIR='..state, 'YMIR_PROC_HARNESS='..harness, ...)
  end
  local function spawn(argv, use_pty, cols, rows)
    local h
    if use_pty then h = assert(pty.spawn(argv, {cwd=project, cols=cols, rows=rows}))
    else h = assert(proc.spawn(argv, {cwd=project})) end
    handles[#handles+1] = h
    return h
  end
  local function process_sample(pid)
    local output = checked(clean('/bin/ps', '-axo', 'pid=,ppid=,rss=,time='))
    local own, child_rss, child_n = nil, 0, 0
    for p, parent, rss, minutes, seconds in output:gmatch('(%d+)%s+(%d+)%s+(%d+)%s+(%d+):([%d.]+)') do
      if tonumber(p) == pid then own = {tonumber(rss), (tonumber(minutes)*60 + tonumber(seconds))*1000} end
      if tonumber(parent) == pid then child_rss, child_n = child_rss + tonumber(rss), child_n + 1 end
    end
    assert(own, 'owned process exited before RSS sample')
    return own[1], own[2], own[1] + child_rss, child_n
  end

  local ok, why = pcall(function()
    row.load_start = load_avg()
    guard(nil, rules, request_log, file)
    for _, dir in ipairs({home, tmp, state}) do assert(fs.mkdir(dir)) end
    checked(clean('/bin/mkdir', '-m', '700', '-p', listen))
    local target = project..'/.ymir/local/sessions/imp1k'
    guard(nil, rules, request_log, file, target..'/session.db')
    checked(clean(fixture_bin, '--fixtures-only', project), {cwd=root, timeout=30})
    checked(clean('/usr/bin/git', 'init', '-q', '--template='), {cwd=project, timeout=15})
    guard(project, rules, request_log, file, target..'/session.db')
    row.large_items = tonumber(checked(clean('/usr/bin/sqlite3', target..'/session.db',
      'select count(*) from item;')))
    assert(row.large_items == 1000, 'fixture item count is not 1000')
    -- The fixture generator writes the UI log, not the agent transcript used by compact/fold.
    local history = [[
      CREATE TABLE IF NOT EXISTS agent_message (n INTEGER PRIMARY KEY AUTOINCREMENT,
        at INTEGER NOT NULL, data TEXT NOT NULL, ctx_window INTEGER NOT NULL DEFAULT 0);
      WITH RECURSIVE messages(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM messages WHERE n<500)
      INSERT INTO agent_message (n, at, data, ctx_window)
        SELECT n, 1767323100000+n,
          json_object('role', CASE WHEN n%2=1 THEN 'user' ELSE 'assistant' END,
            'content', json_array(json_object('type', 'text', 'text', format('%d: %s', n,
              replace(hex(zeroblob(180)), '00', ' the parser reads each field carefully.')))),
            'timestamp', 1767323100000+n, 'stopReason', 'stop', 'model', 'm', 'provider', 'fake',
            'usage', json_object('input', 1000, 'output', 250)), 128000 FROM messages;
    ]]
    checked(clean('/usr/bin/sqlite3', target..'/session.db', history))
    assert(fs.write(file, string.rep('isolated benchmark read fixture\n', 64)))
    assert(fs.write(rules, 'user\tBENCHCODE\tcodemode\t'..json.encode({code=bench_code, language='lua'})..'\n'))

    guard(project, rules, request_log)
    local fake = spawn(clean(fake_bin, '--rules', rules, '--log', request_log, '--text', 'bench done'), true, 200, 5)
    assert(fake:wait_for('/v1', 10000), 'fake provider did not start: '..fake:screen())
    local url = assert(fake:screen():match('http://127%.0%.0%.1:%d+/v1'))
    local function model(...)
      return clean('YMIR_PROVIDER_FAKE_URL='..url, 'YMIR_PROVIDER_FAKE_MODELS=m',
        'YMIR_MODEL=fake/m', 'YMIR_TOOLS=all', ...)
    end
    guard(project, stats)
    local t = now()
    host = spawn(model('YMIR_RUN_STATS='..stats, bin, '--host', '--listen', 'unix:'..listen, '--project', project, '--state', state))
    local socket
    for _ = 1, 20 do
      local line, err = host:read_line(10000)
      assert(line, 'host not ready: '..tostring(err)..' '..host:stderr())
      socket = line:match('^ready unix:(%S+)$')
      if socket then break end
    end
    row.host_ready_line_ms = ms(t)
    assert(socket == listen or socket == zig_socket, 'unexpected socket: '..tostring(socket))
    guard(project, socket)
    conn = assert(sock.connect(socket))
    local id = 0
    local function send(method, params)
      id = id + 1
      assert(conn:send(json.encode({jsonrpc='2.0', id=id, method=method, params=params})))
      return id
    end
    local function collect(want, on_event, done)
      local reply, reply_bytes, reply_at
      local deadline = now() + 20
      for _ = 1, 4000 do
        local left = math.floor((deadline - now()) * 1000)
        assert(left > 0, 'benchmark RPC timed out')
        local line, err = conn:recv(left)
        local received = now()
        assert(line, 'socket receive: '..tostring(err))
        local msg = json.decode(line)
        if msg.method == 'event' and on_event then on_event(msg.params, received, line) end
        if msg.id == want and not msg.method then
          assert(msg.jsonrpc == '2.0')
          reply = assert(msg.result, line:sub(1,500))
          reply_bytes, reply_at = #line, received
        end
        if reply and (not done or done()) then return reply, reply_bytes, reply_at end
      end
      error('benchmark RPC event limit exceeded')
    end
    local function call(method, params) return collect(send(method, params)) end
    local initialized, bytes, received = call('initialize', {
      protocol_version=1, client_info={name='release-bench', version='1'},
    })
    assert(type(initialized) == 'table' and next(initialized) ~= nil, 'empty initialize result')
    v.host_ready_ms = (received - t) * 1000
    row.initialize_response_bytes = bytes
    assert(conn:send('{"jsonrpc":"2.0","method":"initialized","params":{}}'))
    local _, cpu0 = process_sample(host.pid)
    local idle_start = now()
    time.sleep(2)
    local cpu1
    v.host_idle_rss_kib, cpu1 = process_sample(host.pid)
    v.host_idle_cpu_pct = 100 * (cpu1 - cpu0) / ms(idle_start)
    t = now()
    local large = call('session/read', {session='imp1k'})
    v.large_open_ms = ms(t)
    assert(session_of(large) == 'imp1k', 'large session/read returned another session')
    local rss, _, total, children = process_sample(host.pid)
    v.host_large_rss_kib, v.tree_large_rss_kib, row.large_child_count = rss, total, children

    local gui = arm == 'zig' and zig_gui or odin_gui
    if arm == 'zig' and zig_tui then
      local terminal
      local tui_ok, tui_why = pcall(function()
        guard(project, socket)
        local start = now()
        terminal = spawn(model('TERM=xterm-256color', zig_tui, project), true, 120, 40)
        assert(terminal:wait_for('Please change the', 8000), 'TUI did not draw the fixture row: '..terminal:screen())
        v.tui_start_ms = ms(start)
        start = now()
        assert(terminal:send('\r'))
        assert(terminal:wait_for('The parser now reads', 8000),
          'TUI did not draw the long timeline: '..terminal:screen())
        v.tui_open_to_render_ms = ms(start)
        assert(terminal:send('\3'))
        assert(terminal:wait(5000) == 0, 'TUI did not exit normally')
      end)
      if not tui_ok then row.tui_error = tostring(tui_why):sub(1,1200) end
      if terminal then terminal:kill() end
    end
    if gui then
      local app
      local gui_ok, gui_why = pcall(function()
        guard(project, socket, gui_script)
        local script = {'echo BENCH_FRAME', 'wait "The parser now reads" 8000', 'echo BENCH_TIMELINE', 'wait 4500'}
        for i = 1, 20 do
          script[#script+1] = 'wheel 800 480 5'
          script[#script+1] = 'settle'
          script[#script+1] = 'echo BENCH_WHEEL_'..i
        end
        script[#script+1] = 'quit'
        assert(fs.write(gui_script, table.concat(script, '\n')..'\n'))
        local start = now()
        app = spawn(model('YMIR_HEADLESS_REAL=1', 'YMIR_SOFTWARE=1',
          'YMIR_SESSIONS_DIR='..project..'/.ymir/local/sessions', gui, '--headless', gui_script, '--session', 'imp1k', project))
        local function marker(expected)
          local deadline = now() + 12
          for _ = 1, 80 do
            local left = math.floor((deadline - now()) * 1000)
            assert(left > 0, 'GUI deadline: '..expected)
            local line, err = app:read_line(left)
            assert(line, 'GUI '..expected..': '..tostring(err)..' '..app:stderr():sub(-1800))
            if line == expected then return now() end
          end
          error('GUI did not emit '..expected)
        end
        v.gui_first_frame_ms = (marker('BENCH_FRAME') - start) * 1000
        v.gui_timeline_ms = (marker('BENCH_TIMELINE') - start) * 1000
        time.sleep(0.5)
        local _, app_cpu0 = process_sample(app.pid)
        local idle = now()
        time.sleep(2)
        local app_cpu1
        v.gui_idle_rss_kib, app_cpu1 = process_sample(app.pid)
        v.gui_idle_cpu_pct = 100 * (app_cpu1 - app_cpu0) / ms(idle)
        local last = marker('BENCH_WHEEL_1')
        -- Marker intervals include wheel dispatch, repaint, settle frames and client I/O.
        -- These are not isolated frame times.
        row.gui_wheel_ms = {}
        for i = 2, 20 do
          local at = marker('BENCH_WHEEL_'..i)
          row.gui_wheel_ms[#row.gui_wheel_ms+1] = (at-last) * 1000
          last = at
        end
        assert(app:wait(5000) == 0, 'GUI failed: '..app:stderr():sub(-1800))
      end)
      if not gui_ok then row.gui_error = tostring(gui_why) end
      if app then app:kill() end
    end

    t = now()
    local empty = session_of(call('session/create', {root=project}))
    v.empty_create_ms = ms(t)
    assert(empty, 'missing empty session id')
    t = now()
    local empty_read = call('session/read', {session=empty})
    v.empty_read_ms = ms(t)
    assert(session_of(empty_read) == empty, 'empty session/read returned another session')
    call('session/subscribe', {session=empty, after_seq=0})

    local function turn(prompt, code)
      local first, answer, completed, tool_start, tool_end, tool_result
      local start = now()
      local function event(e, at, line)
        if e.session ~= empty then return end
        if not first and (e.type == 'turn.started' or line:find(prompt, 1, true)) then first = at end
        if not answer and line:find('bench done', 1, true) then answer = at end
        if e.type == 'turn.completed' then completed = e end
        if code and line:find('"codemode"', 1, true) then
          if e.type == 'item.started' then tool_start = at end
          if e.type == 'item.completed' then tool_end = at end
        end
        if code and line:find('BENCH-READS-OK', 1, true) and e.type == 'item.completed' then
          tool_result = at
        end
      end
      collect(send('turn/start', {session=empty, input={text=prompt}}), event, function() return completed end)
      assert(answer and completed, 'fake turn did not emit the expected answer')
      if code then
        assert(tool_start and tool_end and tool_result, 'missing codemode start, end or read receipt')
        v.codemode_20_read_ms = (tool_end - tool_start) * 1000
      else
        v.turn_first_event_ms = (first - start) * 1000
        v.turn_first_answer_ms = (answer - start) * 1000
      end
    end
    turn('BENCHPLAIN', false)
    for line in (fs.read(stats) or ''):gmatch('[^\n]+') do
      local call_stats = json.decode(line)
      if call_stats.type == 'call_stats' and call_stats.status == 200 and call_stats.build_ms >= 0 then
        v.request_build_ms = call_stats.build_ms
        row.request_body_bytes = call_stats.bodyBytes
        break
      end
    end
    if not v.request_build_ms then row.request_build_error = 'no successful call_stats record' end
    local code_ok, code_why = pcall(turn, 'BENCHCODE', true)
    if not code_ok then row.codemode_error = tostring(code_why) end

    local compact_ok, compact_why = pcall(function()
      call('settings/write', {session='imp1k', scope='session', key='model', value='fake/m'})
      call('model/list', {session='imp1k'})
      t = now()
      local reply = call('context/compact', {session='imp1k'})
      assert(reply.seq, 'compact did not return a seq: '..json.encode(reply):sub(1,300))
      local elapsed = ms(t)
      local persisted = checked(clean('/usr/bin/sqlite3', '-readonly', target..'/session.db',
        [[select count(*) from item where kind='compaction' and json_extract(data,'$.status')='completed'
          and instr(json_extract(data,'$.data.summary'), 'bench done') > 0;]]))
      row.compact_rows = assert(tonumber(persisted))
      row.compact_rpc_ms = elapsed
      assert(row.compact_rows == 1, 'compact returned without a completed fake-provider summary item')
      return elapsed
    end)
    if compact_ok then v.large_compact_reply_ms = compact_why
    else row.compact_error = tostring(compact_why) end
  end)
  if conn then conn:close() end
  for i = #handles, 1, -1 do handles[i]:kill() end
  assert(safe_root.check(root, nil))
  assert(fs.remove_tree(root))
  row.load_end = load_avg()
  if not ok then row.error = tostring(why) end
  print(json.encode(row))
  assert(ok, tostring(why))
end

for sample = 1, pairs_n do
  if sample % 2 == 1 then
    run('zig', zig, sample)
    run('odin', odin, sample)
  else
    run('odin', odin, sample)
    run('zig', zig, sample)
  end
end
