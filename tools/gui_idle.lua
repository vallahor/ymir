-- macOS: ymir-server script tools/gui_idle.lua /abs/ymir-server /abs/ymir [5|60] [STDERR_FILE]
-- Uses the normal app window, not the fixture loop. The runner needs macOS Accessibility
-- permission to resize its test window. Never activate a window or send keys to the frontmost application.
local server, gui, seconds, log = arg[1], arg[2], tonumber(arg[3] or '5'), arg[4]
assert(server and server:sub(1,1) == '/' and gui and gui:sub(1,1) == '/'
  and (seconds == 5 or seconds == 60) and #arg <= 4,
  'usage: gui_idle.lua /abs/ymir-server /abs/ymir [5|60] [STDERR_FILE]')
assert(fs.exists('/System/Library/Frameworks/ApplicationServices.framework') and fs.exists('/usr/bin/python3'),
  'gui_idle requires macOS with the Command Line Tools Python')
local function check_log()
  local parent = path.dir(log)
  assert(safe_root.check(parent, nil, log))
  assert(not fs.exists(path.join(parent, ".git")), "refuse log in a Git repository")
  assert(not fs.exists(log), "STDERR_FILE must be new")
end
if log then check_log() end
local root = assert(safe_root.new())
local state, project = root..'/state', root..'/project'
local socket = state..'/run/host/server.sock'
local function guard(repo)
  assert(safe_root.check(root, repo, project, root..'/home', root..'/tmp', state, socket))
end
local host, app
local function clean(...)
  return {'/usr/bin/env', '-i', 'PATH=/usr/bin:/bin', 'GIT_CONFIG_NOSYSTEM=1',
    'YMIR_PROC_HARNESS='..assert(safe_root.harness()), 'HOME='..root..'/home',
    'TMPDIR='..root..'/tmp', 'YMIR_STATE_DIR='..state, ...}
end
local function alive(h)
  local code, why = h:wait(0)
  assert(code == nil and why == 'timeout', 'child exited: '..tostring(code or why)..' '..h:stderr())
end
-- Use the macOS AX API directly. It changes only the size of the sole window of this pid.
local resize = [[
import ctypes as C, sys
ax = C.CDLL('/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices')
cf = C.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
ptr, ref = C.c_void_p, C.byref

def bind(lib, name, result, *args):
    fn = getattr(lib, name)
    fn.argtypes, fn.restype = args, result
    return fn

app = bind(ax, 'AXUIElementCreateApplication', ptr, C.c_int)(int(sys.argv[1]))
windows = ptr()
get = bind(ax, 'AXUIElementCopyAttributeValue', C.c_int, ptr, ptr, C.POINTER(ptr))
key = bind(cf, 'CFStringCreateWithCString', ptr, ptr, C.c_char_p, C.c_uint)
code = get(app, key(None, b'AXWindows', 0x08000100), ref(windows))
if code: sys.exit('Cannot read GUI windows (AX error %d). Check Accessibility access.' % code)
count = bind(cf, 'CFArrayGetCount', C.c_long, ptr)(windows)
if count != 1: sys.exit('Expected one window for GUI pid, found %d' % count)
window = bind(cf, 'CFArrayGetValueAtIndex', ptr, ptr, C.c_long)(windows, 0)
size = (C.c_double * 2)(961, 540)
value = bind(ax, 'AXValueCreate', ptr, C.c_uint, ptr)(2, ref(size))  # kAXValueCGSizeType
code = bind(ax, 'AXUIElementSetAttributeValue', C.c_int, ptr, ptr, ptr)(
    window, key(None, b'AXSize', 0x08000100), value)
if code: sys.exit('Cannot resize test window: AX error %d' % code)
]]
local function run()
  guard(nil)
  for _, dir in ipairs({root..'/home', root..'/tmp', state, project}) do assert(fs.mkdir(dir)) end
  guard(nil)
  local init = proc.run(clean('/usr/bin/git', 'init', '-q', '--template='), {cwd=project})
  assert(init.ok, init.stderr)
  guard(project)
  host = assert(proc.spawn(clean(server, '--host', '--state', state, '--project', project),
    {cwd=project}))
  local ready = host:read_line(10000) or ''
  assert(ready == 'ready unix:'..socket, ready..' '..host:stderr())
  guard(project)
  app = assert(proc.spawn(clean('SDL_MAC_BACKGROUND_APP=1', 'SDL_WINDOW_ACTIVATE_WHEN_SHOWN=0',
    gui, '--size', '960x540', '--metrics', project), {cwd=project}))

  -- Redirect neither stream through a shell: the spawn handle owns the exact GUI pid.
  -- stderr() is a bounded snapshot. Refuse a full capture rather than mistake it for idle.
  local cursor, build, present, reason, waiting, frames = 1, 0, 0, '', false, 0
  local width, drawable
  local function sample()
    alive(host)
    alive(app)
    local data = app:stderr()
    assert(#data < 65536, 'GUI stderr capture full')
    for line in data:sub(cursor):gmatch('([^\n]*)\n') do
      if line:match('^metrics_frame ') then
        local b, p, r = line:match('^metrics_frame build=(%d+) present=(%d+) reason=(%S+)')
        assert(b and tonumber(b) >= build and tonumber(p) >= present, line)
        build, present, reason = tonumber(b), tonumber(p), r
        waiting, frames = false, frames + 1
      elseif line:match('^metrics_target window ') then
        width, drawable = line:match('logical=(%d+)x%d+ drawable=(%d+x%d+)')
        assert(width and drawable, line)
      elseif line:match('^metrics_wake ') then
        local p = tonumber(line:match(' present=(%d+)$'))
        assert(p and p >= present, line)
        present, waiting = p, false
      elseif line:match('^metrics_wait ') then
        waiting = (line..' '):match('^metrics_wait indefinite=1 ') ~= nil
      end
      cursor = cursor + #line + 1
    end
  end
  local deadline = time.clock() + 15
  local stable_since, last_frames, last_present = time.clock(), 0, 0
  repeat
    time.sleep(0.05)
    sample()
    if frames ~= last_frames or present ~= last_present then
      stable_since, last_frames, last_present = time.clock(), frames, present
    end
    assert(time.clock() < deadline, 'no settled frame followed by an indefinite wait')
  until waiting and build > 0 and present > 0 and time.clock() - stable_since >= 0.5

  local original_drawable = drawable
  assert(not width or width == '960', 'unexpected initial window width')
  local start, b, p = time.clock(), build, present
  repeat
    time.sleep(0.1)
    sample()
    assert(frames == last_frames and build == b and present == p,
      'unexpected idle work: '..reason..' build='..build..' present='..present)
  until time.clock() - start >= seconds
  print(('idle %.3fs: build=%d present=%d (both unchanged)'):format(time.clock() - start, b, p))
  guard(project)
  local sent = proc.run(clean('/usr/bin/python3', '-I', '-c', resize,
    tostring(app.pid)), {cwd=project, timeout=5})
  assert(sent.ok, sent.stderr)
  deadline = time.clock() + 5
  repeat
    sample()
    if frames > last_frames and (not original_drawable or (width == '961' and drawable ~= original_drawable)) then
      assert(build > b and present > p and reason == 'input', 'unexpected frame after resize: '..reason)
      print(('resize pid %d: build=%d present=%d reason=%s drawable=%s -> %s')
        :format(app.pid, build, present, reason, original_drawable or 'unknown', drawable or 'unknown'))
      return
    end
    time.sleep(0.05)
  until time.clock() >= deadline
  error('no input frame within 5 seconds of resize')
end
local ok, why = pcall(run)
local stderr = app and app:stderr() or ''
if app then app:kill() end
if host then host:kill() end
assert(safe_root.check(root, nil))
assert(fs.remove_tree(root))
if log then
  check_log()
  assert(fs.write(log, stderr))
end
assert(ok, tostring(why)..'\n'..stderr:sub(-1000))
