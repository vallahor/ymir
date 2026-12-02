-- The release: builds ymir for this machine and lays out the folder that a release publishes.
--
--   ymir-server script tools/release.lua [--dry] [--debug] [--gui] [--zig ZIG] [--version V] [--out DIR]
--                                        [--fff FILE | --no-fff] [--repo OWNER/REPO] [--jobs N]
--                                        [--target ARCH-linux|ARCH-windows] [--channel stable|nightly]
--
-- Run it from the repository root. It builds ymir-server and ymir-tui for the host target, or
-- the Linux or Windows target that --target names, with ReleaseFast
-- (`zig build --prefix OUT/stage`), then makes OUT/ymir-VERSION-OS-ARCH with:
--   ymir-server, ymir-tui          the binaries (no ymir-tui on Windows yet)
--   ymir                           the print client on POSIX;
--                                  with --gui: the GUI and its print mode.
--                                  With --gui, licenses/ also holds the licences of SDL,
--                                  stb_truetype and the two fonts
--   libfff_c.*, libfff_c-LICENSE   fff 0.11.0, the file search library the server loads beside its binary, and
--                                  its MIT licence
--   LICENSE, THIRD_PARTY.md        ymir's licence and the third-party notices
--   licenses/NAME-LICENSE*         the licence of each package built into the binaries
--   SHA256SUMS                     the sha256 of every other file, in the format of `sha256sum -c` and
--                                  `shasum -a 256 -c`
-- Then it packs that folder into OUT/ymir-VERSION-OS-ARCH.zip (fs.zip: the same bytes for the same files) and
-- puts the archive's sha256 in OUT/SHA256SUMS, the file that the release publishes beside the archives and that
-- `ymir-server update --install` checks. A line of another archive in OUT/SHA256SUMS stays, so the runs on each
-- system can share one OUT.
-- Options:
--   --dry      prints the plan and checks the inputs of this repository (licence files, packages, and a
--              licence entry or a reason for each dependency); builds and writes nothing.
--              `zig build release_dry` runs it.
--   --debug    builds Debug instead of ReleaseFast: a check of this script, never a release.
--   --gui      builds the GUI variant of ymir (-Dgui) and ships its licences in licenses/.
--   --zig      the zig binary (default: zig on PATH).
--   --version  the version YEAR.wWEEK.dDAY.LN-CHANNEL (shared/Version.zig, lesson 150).
--              Default: the tag v<version> of the channel at HEAD, else today's UTC date with the
--              next free build counter of the day and channel among the git tags (a1 ... z9);
--              +dirty when the tree has changes.
--              The build checks the version with shared/Version.zig (-Dversion).
--   --channel  stable or nightly (default nightly), for the default version.
--   --out      the output folder (default zig-out/release). The script replaces OUT/ymir-VERSION-OS-ARCH.
--   --fff      the fff library to ship (default: the YMIR_FFF_LIB variable, else the library that
--              the build installs from fff's package for the target). --no-fff ships none.
--   --repo     repository for `ymir-server update --check` (default vallahor/ymir).
--   --jobs N   passes -jN to zig build.
--   --target   aarch64-linux or x86_64-linux: the Linux release, also from another system.
--              A Linux release, also one for the host, links glibc 2.29 (LINUX_TARGETS), not the
--              glibc of the host.
--              aarch64-windows or x86_64-windows: the Windows release (WINDOWS_TARGETS), also
--              from another system. It has no ymir-tui; with --gui it has ymir.exe.
-- Exit 0 when the plan holds (--dry) or the folder is made, 1 when an input or a step fails, 2 on a usage error.

local FFF_VERSION = "0.11.0"
local BUILD_SECONDS = 3600
local USAGE = "usage: ymir-server script tools/release.lua [--dry] [--debug] [--gui] [--zig ZIG] [--version V] [--out DIR]\n"
  .. "                                             [--fff FILE | --no-fff] [--repo OWNER/REPO] [--jobs N]\n"
  .. "                                             [--target ARCH-linux|ARCH-windows]"
  .. " [--channel stable|nightly]\n"

-- The zig target of each Linux release. The glibc version is the lowest one that the symbols of
-- the binaries need (pow in libm, GLIBC_2.29; docs/install.md). Without it, Zig links the glibc of
-- the build machine, and a release built on a newer system does not start on an older one.
local LINUX_TARGETS = { aarch64 = "aarch64-linux-gnu.2.29", x86_64 = "x86_64-linux-gnu.2.29" }
-- The zig target of each Windows release: the MinGW ABI, which needs no Windows SDK on the build machine.
local WINDOWS_TARGETS = { aarch64 = "aarch64-windows-gnu", x86_64 = "x86_64-windows-gnu" }

-- The licences of the packages linked into the binaries, one entry per licence file. `package` is a
-- dependency of build.zig.zon (a path "ghostty/uucode" is a dependency of that package's build.zig.zon).
-- The licence is `file` of the package, or `repo`, a file of this repository for a package that has
-- no licence file, or none for a `public_domain` package. `into`: the binaries that link the package
-- (ymir is the GUI, which a release ships with --gui); `posix`: not linked on Windows. `name` is the
-- name THIRD_PARTY.md uses and the release file licenses/NAME-LICENSE.
local SERVER, TUI, GUI = "ymir-server", "ymir-tui", "ymir"
local LICENSES = {
  { name = "tree-sitter", package = "tree_sitter", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-icu", package = "tree_sitter", file = "src/unicode/LICENSE", into = { SERVER } },
  { name = "tree-sitter-lua", package = "grammar_lua", file = "LICENSE.md", into = { SERVER } },
  { name = "tree-sitter-d2ca8efb", package = "grammar_odin", file = "LICENSE", into = { SERVER } },
  { name = "zed-queries-d2ca8efb", repo = "server/src/syntax/queries/odin/LICENSE-zed", into = { SERVER } },
  { name = "tree-sitter-go", package = "grammar_go", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-rust", package = "grammar_rust", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-cpp", package = "grammar_cpp", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-java", package = "grammar_java", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-c-sharp", package = "grammar_csharp", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-ruby", package = "grammar_ruby", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-php", package = "grammar_php", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-yaml", package = "grammar_yaml", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-c", repo = "server/vendor/tree_sitter/c/LICENSE", into = { SERVER } },
  { name = "tree-sitter-python", package = "grammar_python", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-json", package = "grammar_json", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-markdown", package = "grammar_markdown", file = "LICENSE",
    into = { SERVER } },
  { name = "tree-sitter-bash", package = "grammar_bash", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-javascript", repo = "server/vendor/tree_sitter/javascript/LICENSE",
    into = { SERVER } },
  { name = "tree-sitter-typescript", repo = "server/vendor/tree_sitter/typescript/LICENSE",
    into = { SERVER } },
  { name = "tree-sitter-toml", package = "grammar_toml", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-html", package = "grammar_html", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-css", package = "grammar_css", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-dockerfile", package = "grammar_dockerfile", file = "LICENSE",
    into = { SERVER } },
  { name = "tree-sitter-make", package = "grammar_make", file = "LICENSE", into = { SERVER } },
  { name = "tree-sitter-gitignore", package = "grammar_gitignore", file = "LICENSE",
    into = { SERVER } },
  { name = "tree-sitter-gitattributes", package = "grammar_gitattributes", file = "LICENSE",
    into = { SERVER } },
  { name = "tree-sitter-git-config", package = "grammar_gitconfig", file = "LICENSE",
    into = { SERVER } },
  { name = "git-firefly-queries",
    repo = "server/src/syntax/queries/gitignore/LICENSE-git-firefly", into = { SERVER } },
  -- The published crate holds no licence file; the copy is the grammar repository's LICENSE.
  { name = "tree-sitter-zig", package = "grammar_zig", repo = "licenses/tree-sitter-zig-LICENSE", into = { SERVER } },
  -- The PNG codec of read_image: three stb headers, one licence (server/vendor/stb/ORIGIN.md).
  { name = "stb_image", repo = "server/vendor/stb/LICENSE", into = { SERVER } },
  -- macOS links the system library instead; the amalgamation goes into the other targets.
  { name = "SQLite", package = "sqlite", public_domain = true, into = { SERVER } },
  -- Both clients link clay: a --gui release ships its licence also on Windows, where no ymir-tui ships.
  { name = "clay", package = "clay", file = "LICENSE.md", into = { TUI, GUI } },
  -- ghostty-vt: the TUI's terminal and the script library's pty.spawn in the server.
  -- `covers`: Ghostty's own package folders, under the same licence.
  { name = "ghostty", package = "ghostty", file = "LICENSE", into = { SERVER, TUI }, posix = true,
    covers = { "ghostty/wuffs" } },
  { name = "uucode", package = "ghostty/uucode", file = "LICENSE.md", into = { SERVER, TUI }, posix = true },
  -- uucode's LICENSE.md names these two files, which its package does not hold: the copies are the
  -- files of the uucode repository at the commit Ghostty pins.
  { name = "uucode-unicode", package = "ghostty/uucode", repo = "licenses/uucode-LICENSE_unicode",
    into = { SERVER, TUI }, posix = true },
  { name = "uucode-hoehrmann", package = "ghostty/uucode", repo = "licenses/uucode-LICENSE_Bjoern_Hoehrmann",
    into = { SERVER, TUI }, posix = true },
  -- The image decoders of ghostty-vt's Kitty graphics: MIT or Apache-2.0; the release takes MIT.
  { name = "wuffs", package = "ghostty/wuffs/wuffs", file = "LICENSE-MIT", into = { SERVER, TUI }, posix = true },
  { name = "SDL", package = "sdl", file = "LICENSE.txt", into = { GUI } },
  { name = "stb_truetype", package = "stb", file = "LICENSE", into = { GUI } },
  { name = "SourceSans3", package = "font_sans", repo = "ui/gui/fonts/SourceSans3-LICENSE.md", into = { GUI } },
  { name = "SourceCodePro", package = "font_mono", repo = "ui/gui/fonts/SourceCodePro-LICENSE.md", into = { GUI } },
  { name = "lucide", repo = "ui/gui/icons/LICENSE", into = { GUI } },
  { name = "JetBrains-icons", repo = "ui/gui/icons/LICENSE-jetbrains-icons", into = { GUI } },
  { name = "octicons", repo = "ui/gui/icons/LICENSE-octicons", into = { GUI } },
  -- The colors of the theme presets (ui/ymui/themes.zig).
  { name = "catppuccin-palette", repo = "licenses/catppuccin-palette-LICENSE", into = { TUI, GUI } },
  { name = "rose-pine-neovim", repo = "licenses/rose-pine-neovim-LICENSE", into = { TUI, GUI } },
  { name = "nord", repo = "licenses/nord-LICENSE", into = { TUI, GUI } },
  { name = "dracula-visual-studio-code", repo = "licenses/dracula-visual-studio-code-LICENSE", into = { TUI, GUI } },
  { name = "kanagawa-nvim", repo = "licenses/kanagawa-nvim-LICENSE", into = { TUI, GUI } },
  { name = "everforest", repo = "licenses/everforest-LICENSE", into = { TUI, GUI } },
  { name = "onedark-vim", repo = "licenses/onedark-vim-LICENSE", into = { TUI, GUI } },
  { name = "solarized", repo = "licenses/solarized-LICENSE", into = { TUI, GUI } },
  { name = "github-nvim-theme", repo = "licenses/github-nvim-theme-LICENSE", into = { TUI, GUI } },
  { name = "tokyonight-nvim", repo = "licenses/tokyonight-nvim-LICENSE", into = { TUI, GUI } },
  { name = "gruvbox", repo = "licenses/gruvbox-LICENSE", into = { TUI, GUI } },
  { name = "alduin", repo = "licenses/alduin-LICENSE", into = { TUI, GUI } },
  { name = "asciinema", repo = "licenses/asciinema-LICENSE", into = { TUI, GUI } },
  { name = "aurora", repo = "licenses/aurora-LICENSE", into = { TUI, GUI } },
  { name = "ayu", repo = "licenses/ayu-LICENSE", into = { TUI, GUI } },
  { name = "fahrenheit", repo = "licenses/fahrenheit-LICENSE", into = { TUI, GUI } },
  { name = "flexoki", repo = "licenses/flexoki-LICENSE", into = { TUI, GUI } },
  { name = "harper", repo = "licenses/harper-LICENSE", into = { TUI, GUI } },
  { name = "hybrid", repo = "licenses/hybrid-LICENSE", into = { TUI, GUI } },
  { name = "jellybeans", repo = "licenses/jellybeans-LICENSE", into = { TUI, GUI } },
  { name = "macos-classic", repo = "licenses/macos-classic-LICENSE", into = { TUI, GUI } },
  { name = "mellifluous", repo = "licenses/mellifluous-LICENSE", into = { TUI, GUI } },
  { name = "molokai", repo = "licenses/molokai-LICENSE", into = { TUI, GUI } },
  { name = "spaceduck", repo = "licenses/spaceduck-LICENSE", into = { TUI, GUI } },
  { name = "twilight", repo = "licenses/twilight-LICENSE", into = { TUI, GUI } },
  -- fff, the file search library beside ymir-server (build.zig fff_library): MIT. The npm
  -- package of each target holds only the library and package.json ("license": "MIT"); the
  -- copy is the fff repository's LICENSE. `beside`: the release ships it as libfff_c-LICENSE
  -- next to the library (with --no-fff, not at all), not in licenses/.
  { name = "fff", repo = "licenses/fff-LICENSE", into = { SERVER }, beside = true,
    covers = { "fff_darwin_arm64", "fff_darwin_x64", "fff_linux_x64_gnu", "fff_linux_arm64_gnu",
      "fff_linux_x64_musl", "fff_linux_arm64_musl", "fff_win32_x64", "fff_win32_arm64" } },
}

-- The dependencies that no binary links, each with the reason. Every dependency of build.zig.zon,
-- and of each package that LICENSES names, is in LICENSES or here: --dry fails on any other.
local NOT_LINKED = {}
local function not_linked(reason, packages)
  for _, package in ipairs(packages) do NOT_LINKED[package] = reason end
end
not_linked("a tool of the build: the C header translation", { "ghostty/translate_c", "ghostty/aro",
  "ghostty/wuffs/translate_c" })
not_linked("the test images of Ghostty's wuffs package", { "ghostty/wuffs/pixels" })
not_linked("the SIMD code, which ymir turns off (-Dsimd=false)", { "ghostty/highway", "ghostty/simdutf" })
not_linked("ghostty-vt is built without Oniguruma", { "ghostty/oniguruma" })
not_linked("the Ghostty application, not the ghostty-vt module", {
  "ghostty/libxev", "ghostty/vaxis", "ghostty/zigimg", "ghostty/z2d", "ghostty/zig_objc", "ghostty/zig_js",
  "ghostty/zig_wayland", "ghostty/zf", "ghostty/zf_vaxis", "ghostty/zf_vaxis_zigimg", "ghostty/zf_vaxis_uucode",
  "ghostty/gobject", "ghostty/dcimgui", "ghostty/fontconfig", "ghostty/freetype", "ghostty/gtk4_layer_shell",
  "ghostty/harfbuzz", "ghostty/libintl", "ghostty/libpng", "ghostty/macos", "ghostty/opengl", "ghostty/sentry",
  "ghostty/zlib", "ghostty/glslang", "ghostty/spirv_cross", "ghostty/wayland", "ghostty/wayland_protocols",
  "ghostty/plasma_wayland_protocols", "ghostty/jetbrains_mono", "ghostty/nerd_fonts_symbols_only",
  "ghostty/apple_sdk", "ghostty/android_ndk", "ghostty/iterm2_themes",
})
not_linked("the Linux headers of SDL's build", { "sdl/sdl_linux_deps" })
-- The walk over the build.zig.zon files stops at these limits.
local DEPTH_MAX = 4
local DEPENDENCIES_MAX = 256

local function usage(why)
  io.stderr:write("release: " .. why .. "\n" .. USAGE)
  os.exit(2)
end

local FLAGS = { dry = true, debug = true, gui = true, ["no-fff"] = true }
local VALUES = {
  zig = true, version = true, out = true, fff = true, repo = true, jobs = true, target = true,
  channel = true,
}
local opts = {}
local i = 1
while arg[i] ~= nil do
  local name = arg[i]:match("^%-%-([%w%-]+)$")
  if name and FLAGS[name] then
    opts[name] = true
    i = i + 1
  elseif name and VALUES[name] then
    if arg[i + 1] == nil then usage("--" .. name .. " needs a value") end
    opts[name] = arg[i + 1]
    i = i + 2
  else
    usage("unknown argument " .. arg[i])
  end
end
if opts.fff and opts["no-fff"] then usage("--fff and --no-fff exclude each other") end
if opts.jobs and not opts.jobs:match("^%d+$") then usage("--jobs takes a number") end
if opts.repo and not opts.repo:match("^[%w%-%._]+/[%w%-%._]+$") then usage("--repo takes OWNER/REPO") end
if opts.target and not (opts.target:match("^[%w_]+%-linux$") or opts.target:match("^[%w_]+%-windows$")) then
  usage("--target takes ARCH-linux or ARCH-windows")
end
local VERSION_SHAPE = "^[1-9]%d*%.w[1-9]%d?%.d[1-7]%.%l[1-9]%-%l+[%w%.%+]*$"
if opts.version and not opts.version:match(VERSION_SHAPE) then
  usage("--version takes YEAR.wWEEK.dDAY.LN-CHANNEL")
end
if opts.channel and opts.channel ~= "stable" and opts.channel ~= "nightly" then
  usage("--channel takes stable or nightly")
end
if opts.channel and opts.version then usage("--channel and --version exclude each other") end
local channel = opts.channel or "nightly"
local zig = opts.zig or "zig"
local out = opts.out or path.join("zig-out", "release")
local optimize = opts.debug and "Debug" or "ReleaseFast"

local failures = 0
local function fail(msg)
  failures = failures + 1
  print("FAIL " .. msg)
end
local function stop(msg)
  fail(msg)
  print(("release: %d failures"):format(failures))
  os.exit(1)
end

local function git(args)
  local argv = { "git" }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local r = proc.run(argv, { timeout = 60 })
  if not r.ok then return nil end
  return (r.stdout:gsub("%s+$", ""))
end

-- The scheme of shared/Version.zig (lesson 150): YEAR.wWEEK.dDAY.LN-CHANNEL for a UTC date.
-- Week 1 holds January 1 and a new week starts on each Monday, which is d1 (Version.WEEK_START):
-- keep the two the same. A wrong copy fails the build, which parses -Dversion with
-- shared/Version.zig.
local COUNTER_DIGITS = 9
local COUNTER_MAX = 26 * COUNTER_DIGITS - 1

-- YEAR.wWEEK.dDAY of today in UTC.
local function today()
  local t = os.date("!*t")
  local monday_based = (t.wday + 5) % 7 -- os.date: wday 1 is Sunday
  local first = (monday_based - (t.yday - 1)) % 7 -- the week day of January 1
  return ("%d.w%d.d%d"):format(t.year, (t.yday - 1 + first) // 7 + 1, monday_based + 1)
end

-- The version: --version, else the tag v<version> of the channel at HEAD, else today with the
-- next free build counter of the day and channel among the git tags.
local function version_of()
  if opts.version then return opts.version end
  local version
  local tag = git({ "describe", "--tags", "--exact-match", "--match", "v*-" .. channel })
  if tag and tag:match("^v%d+%.w%d+%.d%d%.%l%d%-" .. channel .. "$") then version = tag:sub(2) end
  if not version then
    local prefix = today()
    local next_counter = 0
    local tags = git({ "tag", "--list", "v" .. prefix .. ".*-" .. channel }) or ""
    local pattern = "^v" .. prefix:gsub("%.", "%%.") .. "%.(%l)([1-9])%-" .. channel .. "$"
    for line in tags:gmatch("[^\n]+") do
      local letter, digit = line:match(pattern)
      if letter then
        local counter = (letter:byte() - 97) * COUNTER_DIGITS + tonumber(digit) - 1
        if counter + 1 > next_counter then next_counter = counter + 1 end
      end
    end
    if next_counter > COUNTER_MAX then
      local why = "the %s builds of %s are past z9: no build counter is free today"
      stop(why:format(channel, prefix))
    end
    local letter = string.char(97 + next_counter // COUNTER_DIGITS)
    local counter = letter .. (next_counter % COUNTER_DIGITS + 1)
    version = ("%s.%s-%s"):format(prefix, counter, channel)
  end
  local status = git({ "status", "--porcelain" })
  if status and status ~= "" then version = version .. "+dirty" end
  return version
end

-- The host target from `zig env`: its arch and os.
local function host_target()
  local r = proc.run({ zig, "env" }, { timeout = 60 })
  if not r.ok then return nil, "zig env failed: " .. tostring(r.error) .. " " .. (r.stderr or "") end
  local target = r.stdout:match('%.target%s*=%s*"([^"]+)"')
  local arch, os_name = (target or ""):match("^([%w_]+)%-(%a+)")
  if not arch then return nil, "zig env prints no target" end
  return { arch = arch, os = os_name }
end

-- The dependencies of a build.zig.zon: `names` in file order, and `body` of each by name.
local deps_of_zon = {}
local function deps_of(zon)
  if deps_of_zon[zon] then return deps_of_zon[zon] end
  local text, why = fs.read(zon)
  if not text then return nil, zon .. ": " .. tostring(why) end
  -- No comment holds a brace that counts; a URL loses its tail, which the walk does not read.
  local block = text:gsub("//[^\n]*", ""):match("%.dependencies%s*=%s*%.(%b{})")
  local deps = { names = {}, body = {} }
  for name, body in (block or ""):gmatch("%.([%w_]+)%s*=%s*%.(%b{})") do
    deps.names[#deps.names + 1] = name
    deps.body[name] = body
  end
  deps_of_zon[zon] = deps
  return deps
end

-- The package folder of a dependency: zig-pkg/HASH, with the hash from build.zig.zon, or the folder
-- of a `.path` dependency inside its package.
local function package_dir(dependency)
  local zon, folder = "build.zig.zon", "."
  for name in dependency:gmatch("[^/]+") do
    local deps, why = deps_of(zon)
    if not deps then return nil, why end
    local body = deps.body[name]
    if not body then return nil, zon .. " has no dependency " .. name end
    local hash = body:match('%.hash%s*=%s*"([^"]+)"')
    local relative = body:match('%.path%s*=%s*"%.?/?([^"]+)"')
    if hash then
      folder = path.join("zig-pkg", hash)
    elseif relative then
      folder = path.join(folder, relative)
    else
      return nil, zon .. ": the dependency " .. name .. " has no hash and no path"
    end
    if not fs.is_dir(folder) then return nil, folder .. " is missing (run zig build --fetch)" end
    zon = path.join(folder, "build.zig.zon")
  end
  return folder
end

-- Every dependency of build.zig.zon, and of each package in LICENSES, is in LICENSES or NOT_LINKED.
-- A linked package whose folder is missing (a lazy package not fetched) is noted, not walked.
local function check_dependencies()
  local linked = {}
  for _, licence in ipairs(LICENSES) do
    if licence.package then linked[licence.package] = true end
    for _, package in ipairs(licence.covers or {}) do linked[package] = true end
  end
  local queue, head, count = { { prefix = "", zon = "build.zig.zon", depth = 1 } }, 1, 0
  while queue[head] do
    local item = queue[head]
    head = head + 1
    local deps, why = deps_of(item.zon)
    if not deps then return fail(why) end
    for _, name in ipairs(deps.names) do
      count = count + 1
      if count > DEPENDENCIES_MAX then return fail(("more than %d dependencies"):format(DEPENDENCIES_MAX)) end
      local dependency = item.prefix .. name
      if NOT_LINKED[dependency] then
        -- no code of it goes into a binary
      elseif not linked[dependency] then
        fail(dependency .. ": " .. item.zon .. " names it, but LICENSES has no entry for it and NOT_LINKED no reason")
      elseif item.depth < DEPTH_MAX then
        local dir = package_dir(dependency)
        local zon = dir and path.join(dir, "build.zig.zon")
        if not dir then
          print("note      " .. dependency .. " is not fetched: its dependencies are not checked")
        elseif fs.exists(zon) then
          queue[#queue + 1] = { prefix = dependency .. "/", zon = zon, depth = item.depth + 1 }
        end
      else
        fail(dependency .. ": deeper than " .. DEPTH_MAX .. " packages")
      end
    end
  end
end

local version = version_of()
local target, why
if opts.target then
  local arch, os_name = opts.target:match("^([%w_]+)%-(%a+)$")
  target = { arch = arch, os = os_name }
else
  target, why = host_target()
  if not target then stop(why) end
end
local zig_target = opts.target and ({ linux = LINUX_TARGETS, windows = WINDOWS_TARGETS })[target.os][target.arch]
if target.os == "linux" and not zig_target then stop("no Linux release for " .. target.arch) end
if opts.target and target.os == "windows" and not zig_target then stop("no Windows release for " .. target.arch) end
local windows = target.os == "windows"
local exe = windows and ".exe" or ""
local fff_name = ({ macos = "libfff_c.dylib", windows = "libfff_c.dll" })[target.os] or "libfff_c.so"
local name = ("ymir-%s-%s-%s"):format(version, target.os, target.arch)
local stage = path.join(out, "stage")
local folder = path.join(out, name)

local archive = path.join(out, name .. ".zip")
local release_sums = path.join(out, "SHA256SUMS")

local build = {
  zig, "build", "-Doptimize=" .. optimize, "-Dversion=" .. version, "-Dbuild_id=" .. version,
  "--prefix", stage,
}
if opts.gui then
  build[#build + 1] = "install"
  build[#build + 1] = "gui"
  build[#build + 1] = "-Dgui"
end
local repo = opts.repo or "vallahor/ymir"
build[#build + 1] = "-Drelease_repo=" .. repo
if opts.jobs then build[#build + 1] = "-j" .. opts.jobs end
if zig_target then build[#build + 1] = "-Dtarget=" .. zig_target end

-- The files of the folder: `dest` from `src`. `built`: the build makes src; `needs`: an input the run must get.
local files = {}
local function add(dest, src, kind) files[#files + 1] = { dest = dest, src = src, kind = kind } end
add("ymir-server" .. exe, path.join(stage, "bin", "ymir-server" .. exe), "built")
if not windows then add("ymir-tui", path.join(stage, "bin", "ymir-tui"), "built") end
if not windows or opts.gui then
  add("ymir" .. exe, path.join(stage, "bin", "ymir" .. exe), "built")
end
if not opts["no-fff"] then
  local fff_file = opts.fff or env.get("YMIR_FFF_LIB")
  if fff_file then
    add(fff_name, fff_file, "needs")
  else
    add(fff_name, path.join(stage, "bin", fff_name), "built")
  end
  for _, licence in ipairs(LICENSES) do
    if licence.beside then add("libfff_c-LICENSE", licence.repo, "repo") end
  end
end
add("LICENSE", "LICENSE", "repo")
add("THIRD_PARTY.md", "THIRD_PARTY.md", "repo")
-- The binaries of this release: the GUI with --gui. Its licences go into licenses/ with the others.
local ships = { [SERVER] = true, [TUI] = not windows, [GUI] = opts.gui == true }
local function shipped(licence)
  if licence.posix and windows then return false end
  for _, binary in ipairs(licence.into) do
    if ships[binary] then return true end
  end
  return false
end
for _, licence in ipairs(LICENSES) do
  local src = licence.repo
  if licence.file then
    local dir, missing = package_dir(licence.package)
    if dir then
      src = path.join(dir, licence.file)
    elseif shipped(licence) then
      fail(licence.name .. ": " .. missing)
    end
  end
  if src and shipped(licence) and not licence.beside then
    add(path.join("licenses", licence.name .. "-LICENSE" .. path.ext(src)), src, "repo")
  elseif licence.repo and not fs.exists(licence.repo) then
    fail(licence.name .. ": " .. licence.repo .. " is missing")
  end
end
check_dependencies()

-- The inputs of this repository exist now; a built file comes from the build; the fff library is an input.
local notices = fs.read("THIRD_PARTY.md") or ""
for _, licence in ipairs(LICENSES) do
  if not notices:find(licence.name, 1, true) then fail("THIRD_PARTY.md does not name " .. licence.name) end
end
for _, f in ipairs(files) do
  if f.kind == "repo" and not fs.exists(f.src) then fail(f.dest .. ": " .. f.src .. " is missing") end
  if f.kind == "needs" and not opts.dry and not (f.src and fs.exists(f.src)) then
    fail(f.dest .. ": no fff " .. FFF_VERSION .. " library (pass --fff FILE, set YMIR_FFF_LIB or pass --no-fff)")
  end
end

print(("release %s%s"):format(name, opts.dry and " (dry: nothing is built or written)" or ""))
print("version   " .. version .. " (tag v" .. version:gsub("%+.*", "") .. ")")
print("optimize  " .. optimize .. (opts.debug and " (a check of the script, not a release)" or ""))
print("build     " .. table.concat(build, " "))
print("folder    " .. folder)
for _, f in ipairs(files) do
  local from = f.src or "(none yet)"
  if f.kind == "built" then from = from .. " (built)" end
  if f.kind == "needs" then from = from .. " (fff " .. FFF_VERSION .. ")" end
  print(("file      %-34s from %s"):format(f.dest, from))
end
print("file      SHA256SUMS                         the sha256 of every file above")
print("archive   " .. archive .. " (the folder, packed)")
print("sums      " .. release_sums .. " (the archive's sha256; the lines of other archives stay)")
if not windows and target.os ~= "macos" then
  print("note      SQLite is built in from its public-domain amalgamation; it has no licence file")
end
if failures > 0 or opts.dry then
  print(("release: %d files, %d failures"):format(#files + 1, failures))
  os.exit(failures == 0 and 0 or 1)
end

-- The run: build, copy, sum.
local r = proc.run(build, { timeout = BUILD_SECONDS })
if not r.ok then stop("zig build: " .. tostring(r.error) .. "\n" .. (r.stderr or ""):sub(-4000)) end
assert(fs.remove_tree(folder))
assert(fs.mkdir(path.join(folder, "licenses")))
local sums = {}
for _, f in ipairs(files) do
  local dest = path.join(folder, f.dest)
  assert(fs.mkdir(path.dir(dest)))
  local copied, copy_why = fs.copy(f.src, dest)
  if not copied then stop(copy_why) end
  local sum, sum_why = fs.sha256(dest)
  if not sum then stop(sum_why) end
  sums[#sums + 1] = sum .. "  " .. f.dest
end
table.sort(sums, function(a, b) return a:sub(67) < b:sub(67) end)
assert(fs.write(path.join(folder, "SHA256SUMS"), table.concat(sums, "\n") .. "\n"))
fs.remove_tree(stage)
print(("release: %d files in %s"):format(#files + 1, folder))

-- The archive and its line in the release's SHA256SUMS.
local packed, pack_why = fs.zip(folder, archive)
if not packed then stop("fs.zip: " .. tostring(pack_why)) end
local archive_sum, archive_why = fs.sha256(archive)
if not archive_sum then stop(archive_why) end
local archive_name = path.base(archive)
local lines = { archive_sum .. "  " .. archive_name }
for line in (fs.read(release_sums) or ""):gmatch("[^\n]+") do
  if line:sub(67) ~= archive_name then lines[#lines + 1] = line end
end
table.sort(lines, function(a, b) return a:sub(67) < b:sub(67) end)
assert(fs.write(release_sums, table.concat(lines, "\n") .. "\n"))
print(("release: %s and its sha256 in %s"):format(archive, release_sums))
print("note      the binaries are unsigned (docs/install.md)")
