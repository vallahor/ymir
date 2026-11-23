-- Run at every checkpoint, passing its already built GUI and a new PNG path:
-- ymir-server script tools/capture_slash_menu.lua /absolute/bin/ymir /absolute/step.png
-- The script makes no build. Only scene.png leaves the private root.
assert(#arg == 2 and arg[1]:sub(1,1) == '/' and arg[2]:sub(1,1) == '/',
  'expected absolute GUI and output PNG paths')
local script = arg[0]:sub(1,1) == '/' and arg[0] or path.join(fs.cwd(), arg[0])
local scene = path.join(path.dir(path.dir(script)), 'ui/gui/testdata/06-slash-menu.json')
local output = arg[2]
local function check_output()
  local parent = path.dir(output)
  assert(safe_root.check(parent, nil, output))
  assert(not fs.exists(path.join(parent, ".git")), "refuse output in a Git repository")
  assert(not fs.exists(output), "output must be new")
end
check_output()
local root = assert(safe_root.new())
local home, state, tmp = root..'/home', root..'/state', root..'/tmp'
local png_file = root..'/scene.png'
local function guard(project)
  local socket = state..'/run/host/server.sock'
  assert(safe_root.check(root, project, root, home, state, tmp, socket, png_file))
end
local function clean(...)
  return {'/usr/bin/env', '-i', 'PATH=/usr/bin:/bin', 'GIT_CONFIG_NOSYSTEM=1',
    'YMIR_PROC_HARNESS='..assert(safe_root.harness()), 'HOME='..home,
    'YMIR_STATE_DIR='..state, 'TMPDIR='..tmp, 'TZ=UTC', ...}
end
local function capture()
  guard(nil)
  for _, d in ipairs({home, state, tmp}) do assert(fs.mkdir(d)) end
  guard(nil)
  local init = proc.run(clean('/usr/bin/git', 'init', '-q', '--template='), {cwd=root})
  assert(init.ok, init.stderr)
  guard(root)
  local r = proc.run(clean(arg[1], '--fixture', scene, '--capture', png_file,
    '--size', '1400x900', '--scale', '2', '--frames', '3'), {cwd=root, timeout=90})
  assert(r.ok, (r.error or '')..' '..r.stderr..' '..r.stdout)
  guard(root)
  local png = assert(fs.read(png_file))
  assert(png:sub(1,8)=='\137PNG\r\n\26\n' and png:sub(17,24)==string.pack('>I4I4',2800,1800),
    'expected 2800 x 1800 PNG')
  check_output()
  assert(fs.mkdir(path.dir(output)))
  assert(fs.write(output, png))
end
local ok, err = pcall(capture)
assert(safe_root.check(root, root))
assert(fs.remove_tree(root))
assert(ok, err)
