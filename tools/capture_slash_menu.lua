-- Run at every checkpoint, passing its already built GUI and a new PNG path:
-- ymir-server script tools/capture_slash_menu.lua /absolute/bin/ymir /absolute/step.png
-- The script makes no build. Only scene.png leaves the private root.
assert(#arg == 2 and arg[1]:sub(1,1) == '/' and arg[2]:sub(1,1) == '/',
  'expected absolute GUI and output PNG paths')
local scene = path.join(fs.cwd(), path.dir(arg[0]), '../ui/gui/testdata/06-slash-menu.json')
local made = proc.run({'mktemp', '-d', '/tmp/ys.XXXXXXXX'}, {timeout=10})
assert(made.ok, made.stderr)
local root = made.stdout:match('^(/tmp/ys%.%w+)%s*$')
assert(root, 'unexpected mktemp output')
local function capture()
  for _, d in ipairs({'home','state','tmp'}) do assert(fs.mkdir(path.join(root,d))) end
  local r = proc.run({'env','-i','PATH=/usr/bin:/bin','HOME='..root..'/home',
    'YMIR_STATE_DIR='..root..'/state','TMPDIR='..root..'/tmp','TZ=UTC',
    arg[1],'--fixture',scene,'--capture','scene.png','--size','1400x900','--scale','2',
    '--frames','3'}, {cwd=root, timeout=90})
  assert(r.ok, (r.error or '')..' '..r.stderr..' '..r.stdout)
  local png = assert(fs.read(path.join(root,'scene.png')))
  assert(png:sub(1,8)=='\137PNG\r\n\26\n' and png:sub(17,24)==string.pack('>I4I4',2800,1800),
    'expected 2800 x 1800 PNG')
  assert(fs.mkdir(path.dir(arg[2])))
  assert(fs.write(arg[2],png))
end
local ok, err = pcall(capture)
assert(fs.remove_tree(root))
assert(ok, err)
