-- zig build gui_pacing_probe -Dgui -j1 -p OUTPUT
-- ymir-server script tools/gui_pacing_probe.lua /abs/OUTPUT/bin/gui-pacing-probe
-- This private background window never receives OS input and does not connect to a host.
local exe=assert(arg[1]); assert(#arg==1 and exe:sub(1,1)=='/')
local scratch=assert(env.get('YMIR_SCRATCH')); assert(scratch:sub(1,1)=='/')
local made=proc.run({'/usr/bin/mktemp','-d',scratch..'/pace.XXXXXX'},{timeout=5})
assert(made.ok,made.stderr)
local root=assert(made.stdout:match('^([^\n]+)\n$'))
for _,dir in ipairs({'tmp','home','state','project'}) do assert(fs.mkdir(root..'/'..dir)) end
print('receipt '..root)
local r=proc.run({'/usr/bin/env','-i','PATH=/usr/bin:/bin','HOME='..root..'/home',
  'TMPDIR='..root..'/tmp','YMIR_STATE_DIR='..root..'/state','SDL_MAC_BACKGROUND_APP=1',
  'SDL_WINDOW_ACTIVATE_WHEN_SHOWN=0',exe},{cwd=root..'/project',timeout=10})
assert(fs.write(root..'/pacing.log',r.stderr)); print(r.stderr)
assert(r.ok,r.error or 'pacing probe failed')
