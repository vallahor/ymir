-- From the repo root on macOS. Build only the opt-in native executable:
-- zig build gui_scroll_probe -Dgui -j1 -p OUTPUT
-- Set YMIR_SCRATCH to a private scratch directory. Then run:
-- ymir-server script tools/gui_scroll_probe.lua /abs/OUTPUT/bin/gui-scroll-probe
-- No host connection. The test window drives its own SDL queue; this runner only observes it.
local exe = assert(arg[1])
assert(#arg == 1 and exe:sub(1,1) == '/')
local scratch = assert(env.get('YMIR_SCRATCH'))
assert(scratch:sub(1,1) == '/')
local made = proc.run({'/usr/bin/mktemp','-d',scratch..'/sw.XXXXXX'},{timeout=5})
assert(made.ok, made.stderr)
local root = assert(made.stdout:match('^([^\n]+)\n$'))
print('receipt '..root)
for _, name in ipairs({'home','tmp','state','project'}) do assert(fs.mkdir(root..'/'..name)) end
local function clean(...)
  return {'/usr/bin/env','-i','PATH=/usr/bin:/bin','HOME='..root..'/home','TMPDIR='..root..'/tmp',
    'YMIR_STATE_DIR='..root..'/state','SDL_MAC_BACKGROUND_APP=1',
    'SDL_WINDOW_ACTIVATE_WHEN_SHOWN=0',...}
end
local project = root..'/project'
local app = assert(proc.spawn(clean(exe),{cwd=project}))
local function run()
  local windows = {}
  for _,phase in ipairs({'before','after'}) do
    local deadline = time.clock()+10
    local ready = project..'/'..phase..'.ready'
    local marker
    repeat
      assert(app:wait(0)==nil,'probe exited before '..phase)
      assert(time.clock()<deadline,'phase timeout: '..phase)
      time.sleep(0.02)
      marker = fs.exists(ready) and assert(fs.read(ready)) or ''
    until marker:sub(-1)=='\n'
    local wid = marker:match('^([1-9]%d*)\n$')
    local status = 'capture unavailable: '..marker
    if wid then
      -- The probe obtains this ID from its own NSWindow, never a window list.
      local r = proc.run(clean('/usr/sbin/screencapture','-x','-o','-l',wid,phase..'.png'),
        {cwd=root,timeout=5})
      if r.ok then windows[phase]=wid end
      status = ('pid=%d window=%s %s'):format(app.pid,wid,r.ok and 'captured' or r.stderr)
    end
    print(phase..': '..status)
    assert(fs.write(root..'/'..phase..'.log',status))
    assert(fs.write(project..'/'..phase..'.ack',''))
  end
  assert(app:wait(5000)==0,'native probe did not complete')
  if windows.before and windows.after then
    assert(windows.before==windows.after,'capture window changed')
    -- Compare decoded bitmaps, not PNG metadata or compression.
    for _,phase in ipairs({'before','after'}) do
      local r = proc.run(clean('/usr/bin/sips','-s','format','bmp',phase..'.png',
        '--out',phase..'.bmp'),{cwd=root,timeout=5})
      assert(r.ok,r.stderr)
    end
    local before = assert(fs.read(root..'/before.bmp'))
    assert(before~=assert(fs.read(root..'/after.bmp')),'unchanged window')
    print('changed window bitmaps: '..windows.before)
  end
end
local ok,why=pcall(run)
local metrics=app:stderr(); if not ok then app:kill() end
assert(fs.write(root..'/metrics.log',metrics)); print(metrics)
assert(ok,why)
