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
-- sips writes top-down 32-bit BMP on macOS. Reject other layouts. The capture
-- includes the title bar; the drawable is bottom-aligned inside the window.
local function timeline_diff(a,b,g)
  local function layout(s)
    assert(s:sub(1,2)=='BM')
    local offset=string.unpack('<I4',s,11)
    local w,h,planes,bits=string.unpack('<i4i4I2I2',s,19)
    assert(w==g.w and -h>=g.h and planes==1 and bits==32,'unexpected bitmap layout')
    assert(offset+w*(-h)*4<=#s)
    return offset,w,-h
  end
  local oa,w,h=layout(a)
  local ob,wb,hb=layout(b)
  assert(w==wb and h==hb and g.x>=0 and g.y>=0 and g.vw>0 and g.vh>0)
  assert(g.x+g.vw<=w and g.y+g.vh<=g.h)
  local changed=0
  for y=g.y,g.y+g.vh-1 do
    local row=((h-g.h+y)*w+g.x)*4
    for x=0,g.vw-1 do
      local p=row+x*4+1
      if a:sub(oa+p,oa+p+2)~=b:sub(ob+p,ob+p+2) then changed=changed+1 end
    end
  end
  return changed
end
local function run()
  local windows,geom = {},nil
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
    local wid,w,h,x,y,vw,vh = marker:match('^([1-9]%d*) (%d+) (%d+) (%d+) (%d+) (%d+) (%d+)\n$')
    local status = 'capture unavailable: '..marker
    if wid then
      geom = {w=tonumber(w),h=tonumber(h),x=tonumber(x),y=tonumber(y),
        vw=tonumber(vw),vh=tonumber(vh)}
      assert(app:wait(0)==nil,'probe exited before capture')
      -- The probe obtains this ID from its own NSWindow, never a window list.
      local r = proc.run(clean('/usr/sbin/screencapture','-x','-o','-l',wid,phase..'.png'),
        {cwd=root,timeout=5})
      if r.ok then windows[phase]=marker end
      status = ('pid=%d window=%s %s'):format(app.pid,wid,r.ok and 'captured' or r.stderr)
    end
    print(phase..': '..status)
    assert(fs.write(root..'/'..phase..'.log',status))
    assert(fs.write(project..'/'..phase..'.ack',''))
  end
  assert(app:wait(5000)==0,'native probe did not complete')
  assert(windows.before and windows.after,'window capture unavailable; see phase logs')
  do
    assert(windows.before==windows.after,'capture window changed')
    -- Compare decoded bitmaps, not PNG metadata or compression.
    for _,phase in ipairs({'before','after'}) do
      local r = proc.run(clean('/usr/bin/sips','-s','format','bmp',phase..'.png',
        '--out',phase..'.bmp'),{cwd=root,timeout=5})
      assert(r.ok,r.stderr)
    end
    local before = assert(fs.read(root..'/before.bmp'))
    local changed=timeline_diff(before,assert(fs.read(root..'/after.bmp')),geom)
    local result=('timeline_rgb_changed=%d/%d'):format(changed,geom.vw*geom.vh)
    print(result)
    assert(fs.write(root..'/bitmap.log',result..'\n'))
    assert(changed>0,'unchanged timeline bitmap')
  end
end
local ok,why=pcall(run)
local metrics=app:stderr(); if not ok then app:kill() end
assert(fs.write(root..'/metrics.log',metrics)); print(metrics)
assert(ok,why)
