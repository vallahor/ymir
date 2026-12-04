# Third-party notices

ymir is MIT licensed (`LICENSE`). This file lists the third-party code that the build uses: the packages of
`build.zig.zon` and of the packages they pull in (the `zig-pkg/` folder after `zig build --fetch`), and the fff
library that a release ships beside `ymir-server`. `zig build release` copies the licence file of each package
that goes into a binary into the `licenses/` folder of the release. The table `LICENSES` of
`tools/release/plan.zig` names each linked
package and its licence, and its table `NOT_LINKED` gives the reason for each package that no binary links:
`zig build release_dry` fails when a dependency is in neither table.

## Shipped in the binaries or beside them

The server builds the pinned JavaScript, TypeScript and C parsers and embeds their highlight
queries. See `server/vendor/tree_sitter/` for the source pins, digests and MIT licences.
The release includes both licences.

| Package | Version or source | Where it goes | Licence | Licence file |
| --- | --- | --- | --- | --- |
| tree-sitter runtime | crate 0.27.1 | ymir-server | MIT | `LICENSE` of the package |
| ICU headers in the tree-sitter runtime | `src/unicode` of the crate | ymir-server | Unicode licence (ICU 58 and later) | `src/unicode/LICENSE` of the package (release: `tree-sitter-icu-LICENSE`) |
| tree-sitter-lua | tree-sitter-grammars, pinned commit | ymir-server | MIT | `LICENSE.md` of the package |
| tree-sitter-go | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-rust | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-cpp | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-java | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-c-sharp | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-ruby | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-php | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-yaml | tree-sitter-grammars, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-c | tree-sitter, pinned commit (`server/vendor/tree_sitter/c`) | ymir-server | MIT | `server/vendor/tree_sitter/c/LICENSE` |
| tree-sitter-python | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-json | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-markdown (the block grammar) | tree-sitter-grammars, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-bash | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-javascript | tree-sitter, pinned commit (`server/vendor/tree_sitter/javascript`) | ymir-server | MIT | `server/vendor/tree_sitter/javascript/LICENSE` |
| tree-sitter-typescript (the typescript and tsx grammars) | tree-sitter, pinned commit (`server/vendor/tree_sitter/typescript`) | ymir-server | MIT | `server/vendor/tree_sitter/typescript/LICENSE` |
| tree-sitter-toml | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-html | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-css | tree-sitter, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-dockerfile | camdencheek, v0.2.0 | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-make | tree-sitter-grammars, v1.1.1 | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-gitignore | shunsambongi, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-gitattributes | tree-sitter-grammars, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| tree-sitter-git-config | the-mikedavis, pinned commit | ymir-server | MIT | `LICENSE` of the package |
| git-firefly-queries (the gitignore highlight query) | git_firefly, commit `c63c6c0287ab5c8eb3872cf2bc8803e21c7a9675` | ymir-server, embedded | Apache-2.0 | `server/src/syntax/queries/gitignore/LICENSE-git-firefly` |
| tree-sitter-zig | crate 1.1.2 | ymir-server | MIT | `licenses/tree-sitter-zig-LICENSE` (the crate has no licence file) |
| tree-sitter-d2ca8efb | tree-sitter-grammars, revision `d2ca8efb4487e156a60d5bd6db2598b872629403` in `build.zig.zon` | ymir-server | MIT | `LICENSE` of the package (Amaan Qureshi) |
| zed-queries-d2ca8efb (highlights and outline for that grammar) | Zed extension v0.3.16 | ymir-server, embedded | MIT | `LICENSE-zed` beside the query files (Mo Nematzadeh) |
| highlights.scm of the other built-in grammars | `queries/highlights.scm` of the grammar's package above, at its pinned version | ymir-server, embedded (server/src/syntax/grammars.zig) | the licence of its grammar package (MIT) | the licence file of the grammar package, as above |
| SQLite | amalgamation 3.51.0 | ymir-server on Linux and Windows (macOS uses the system library) | public domain | none: the source says the author disclaims copyright |
| clay | pinned commit | ymir-tui, ymir (the GUI) | zlib | `LICENSE.md` of the package |
| ghostty (the `ghostty-vt` module) | 1.4.1-dev, pinned commit | ymir-tui; ymir-server on macOS and Linux (the script library's `pty.spawn`) | MIT | `LICENSE` of the package |
| uucode | 0.2.0, the copy Ghostty pins | with ghostty | MIT | `LICENSE.md` of the package |
| uucode-unicode: the Unicode data of uucode | Unicode 18.0.0 data, the copy Ghostty pins | with ghostty | Unicode licence V3 | `licenses/uucode-LICENSE_unicode` (release: `uucode-unicode-LICENSE`) |
| uucode-hoehrmann: the UTF-8 decoder of uucode | Bjoern Hoehrmann's DFA decoder | with ghostty | MIT | `licenses/uucode-LICENSE_Bjoern_Hoehrmann` (release: `uucode-hoehrmann-LICENSE`) |
| wuffs | 0.4.0-alpha.10, the copy Ghostty pins | with ghostty (the image decoders of its Kitty graphics) | MIT or Apache-2.0; ymir takes MIT | `LICENSE-MIT` of the package |
| fff (`libfff_c`) | 0.11.0 | beside ymir-server in a release | MIT | `licenses/fff-LICENSE` |
| sherpa-onnx C API header | v2.0.1 (`af2d8d81dbfa61c4cea4c568da78f3982edca005`) | GUI local voice input (engine and models are optional runtime installs) | Apache-2.0 | `ui/gui/sherpa/LICENSE` |
| SDL | SDL 3.4.20, castholm/SDL pinned commit | ymir (the GUI) | zlib | `LICENSE.txt` of the package (installed as `share/licenses/ymir/SDL-LICENSE.txt`) |
| Zig standard library, `lib/std/Io/Threaded.zig` (threads, futex, thread parking) | Zig 0.17.1: the std of the zig that runs the build, patched at build time by `tools/threaded_patch.zig` for thread parking on Windows (`shared/io_threaded.zig`) | ymir (the GUI) on Windows | MIT, Copyright (c) Zig contributors | `licenses/zig-LICENSE` (the `LICENSE` of the Zig 0.17.1 distribution) |
| stb_image, stb_image_resize2, stb_image_write | v2.32, v2.50, v1.18 (`server/vendor/stb/ORIGIN.md`) | ymir-server | MIT or public domain | `server/vendor/stb/LICENSE` (release: `stb_image-LICENSE`) |
| stb_truetype | nothings/stb, pinned commit | ymir (the GUI) | MIT or public domain | `LICENSE` of the package (installed as `share/licenses/ymir/stb-LICENSE.txt`) |
| Source Sans 3 (Regular, Semibold) | 3.052R | ymir (the GUI), embedded | SIL OFL 1.1 | `ui/gui/fonts/SourceSans3-LICENSE.md` |
| Source Code Pro (Regular) | 2.042R | ymir (the GUI), embedded | SIL OFL 1.1 | `ui/gui/fonts/SourceCodePro-LICENSE.md` |
| lucide (action icon font) | `ui/gui/icons/lucide.ttf` | ymir (the GUI), embedded | ISC; MIT for the Feather subset | `ui/gui/icons/LICENSE` |
| octicons (action icon subset) | `ui/gui/icons/lucide.ttf` | ymir (the GUI), embedded | MIT | `ui/gui/icons/LICENSE-octicons` |
| JetBrains-icons (file badges) | `ui/gui/icons/files.ttf` | ymir (the GUI), embedded | Apache-2.0 and MIT | `ui/gui/icons/LICENSE-jetbrains-icons` |
| Catppuccin palette (the colors of the four flavors in `ui/ymui/themes.zig`) | v1.8.0, https://github.com/catppuccin/palette/blob/07d02aa110ef9eb7e7427afca5c73ba9cf7f8ebd/palette.json | ymir-tui, ymir (the GUI) | MIT | `licenses/catppuccin-palette-LICENSE` |
| Rosé Pine palette (the main, Moon and Dawn colors in `ui/ymui/themes.zig`) | https://github.com/rose-pine/neovim/blob/ff483051a47e27d84bdef47703538df1ed9f4a47/lua/rose-pine/palette.lua | ymir-tui, ymir (the GUI) | MIT | `licenses/rose-pine-neovim-LICENSE` |
| Nord palette (the colors in `ui/ymui/themes.zig`) | https://github.com/nordtheme/nord/blob/1cef71605416a222e57225b544540ce0fcec18d4/src/nord.css | ymir-tui, ymir (the GUI) | MIT | `licenses/nord-LICENSE` |
| Dracula palette (the colors in `ui/ymui/themes.zig`) | https://github.com/dracula/visual-studio-code/blob/b50e62e320906d5f57a8bf05fd6ddf23b890d6dd/src/dracula.yml | ymir-tui, ymir (the GUI) | MIT | `licenses/dracula-visual-studio-code-LICENSE` |
| Kanagawa palette (the Wave colors in `ui/ymui/themes.zig`) | https://github.com/rebelot/kanagawa.nvim/blob/bb85e4bfc8d89b0e62c8fa53ccdd13d12e2f77b3/lua/kanagawa/colors.lua | ymir-tui, ymir (the GUI) | MIT | `licenses/kanagawa-nvim-LICENSE` |
| Everforest palette (the dark, medium colors in `ui/ymui/themes.zig`) | https://github.com/sainnhe/everforest/blob/85a86eb62409e3ec88713bff3d1b9d7374e112e4/autoload/everforest.vim | ymir-tui, ymir (the GUI) | MIT | `licenses/everforest-LICENSE` |
| One Dark palette (the colors in `ui/ymui/themes.zig`) | https://github.com/joshdick/onedark.vim/blob/47bec7a6196a843dad195d2666c3ac84c6e80c78/autoload/onedark.vim | ymir-tui, ymir (the GUI) | MIT | `licenses/onedark-vim-LICENSE` |
| Solarized palette (the dark and light colors in `ui/ymui/themes.zig`) | https://github.com/altercation/solarized/blob/62f656a02f93c5190a8753159e34b385588d5ff3/README.md | ymir-tui, ymir (the GUI) | MIT | `licenses/solarized-LICENSE` |
| GitHub palette (the Dark Default and Light Default colors in `ui/ymui/themes.zig`) | https://github.com/projekt0n/github-nvim-theme/blob/c106c9472154d6b2c74b74565616b877ae8ed31d/lua/github-theme/palette/github_dark_default.lua and `github_light_default.lua` | ymir-tui, ymir (the GUI) | MIT | `licenses/github-nvim-theme-LICENSE` |
| Tokyo Night palette (the Night, Storm and Day colors in `ui/ymui/themes.zig`) | https://github.com/folke/tokyonight.nvim/blob/cdc07ac78467a233fd62c493de29a17e0cf2b2b6/extras/lua/tokyonight_night.lua, `tokyonight_storm.lua` and `tokyonight_day.lua` | ymir-tui, ymir (the GUI) | Apache-2.0 (the repository has no NOTICE file) | `licenses/tokyonight-nvim-LICENSE` |
| Gruvbox palette (the dark and light colors in `ui/ymui/themes.zig`) | https://github.com/gruvbox-community/gruvbox/blob/180ad85971343df68be3422a5630fa84e45a9ab2/colors/gruvbox.vim | ymir-tui, ymir (the GUI) | MIT | `licenses/gruvbox-LICENSE` |
| Ayu palette (Dark and Light, Zed Industries) | [gpui-kit data from Zed](https://github.com/zed-industries/zed/tree/e62dd2a0e584154886ff86cc1e9e3e060558b977/assets/themes/ayu) | ymir-tui, ymir (the GUI) | MIT | `licenses/ayu-LICENSE` |
| Alduin (Alessandro Yorba) palette | https://github.com/AlessandroYorba/Alduin/blob/master/colors/alduin.vim | ymir-tui, ymir (the GUI) | MIT | `licenses/alduin-LICENSE` |
| Asciinema (asciinema.org) palette | https://github.com/asciinema/asciinema-player | ymir-tui, ymir (the GUI) | Apache-2.0 | `licenses/asciinema-LICENSE` |
| Aurora Light (Longbridge) palette | https://github.com/longbridge/gpui-kit/blob/main/themes/aurora.json | ymir-tui, ymir (the GUI) | Apache-2.0 | `licenses/aurora-LICENSE` |
| Everforest Light (sainnhe) palette | https://github.com/sainnhe/everforest | ymir-tui, ymir (the GUI) | MIT | `licenses/everforest-LICENSE` |
| Fahrenheit (fcpg; iTerm2-Color-Schemes) palette | https://github.com/fcpg/vim-fahrenheit | ymir-tui, ymir (the GUI) | CC BY-SA 4.0 (palette) | `licenses/fahrenheit-LICENSE` |
| Flexoki (Steph Ango) palette | https://github.com/kepano/flexoki | ymir-tui, ymir (the GUI) | MIT | `licenses/flexoki-LICENSE` |
| Harper (Jan T. Sott; iTerm2-Color-Schemes) palette | https://github.com/idleberg/Harper-iTerm2 | ymir-tui, ymir (the GUI) | CC BY-SA 4.0 (palette) | `licenses/harper-LICENSE` |
| Hybrid (Andrew Wong) palette | https://github.com/w0ng/vim-hybrid/blob/master/colors/hybrid.vim | ymir-tui, ymir (the GUI) | MIT | `licenses/hybrid-LICENSE` |
| Jellybeans (NanoTech) palette | https://github.com/nanotech/jellybeans.vim/blob/master/colors/jellybeans.vim | ymir-tui, ymir (the GUI) | MIT | `licenses/jellybeans-LICENSE` |
| macOS Classic (huacnlee) palette | https://github.com/huacnlee/zed-theme-macos-classic | ymir-tui, ymir (the GUI) | MIT | `licenses/macos-classic-LICENSE` |
| Mellifluous (Ramojus Lapinskas) palette | https://github.com/ramojus/mellifluous.nvim | ymir-tui, ymir (the GUI) | MIT | `licenses/mellifluous-LICENSE` |
| Molokai (Tomas Restrepo) palette | https://github.com/tomasr/molokai | ymir-tui, ymir (the GUI) | MIT | `licenses/molokai-LICENSE` |
| Spaceduck (Guillermo Rodriguez) palette | https://github.com/pineapplegiant/spaceduck | ymir-tui, ymir (the GUI) | MIT | `licenses/spaceduck-LICENSE` |
| Tokyo Moon (Folke Lemaitre) palette | https://github.com/folke/tokyonight.nvim | ymir-tui, ymir (the GUI) | Apache-2.0 | `licenses/tokyonight-nvim-LICENSE` |
| Twilight (MacroMates; theme by Michael Sheets) palette | https://github.com/textmate/themes.tmbundle/blob/master/Themes/Twilight.tmTheme | ymir-tui, ymir (the GUI) | TextMate bundle licence | `licenses/twilight-LICENSE` |

A release has ymir-server and ymir-tui (ymir-server only on Windows). `zig build release -Dgui` also ships ymir,
the GUI, and puts the licences of clay, SDL, stb_truetype, Source Sans 3 and Source Code Pro into the release's
`licenses/` folder (`clay-LICENSE.md`, `SDL-LICENSE.txt`, `stb_truetype-LICENSE`, `SourceSans3-LICENSE.md`,
`SourceCodePro-LICENSE.md`); clay's licence ships also on Windows, where no ymir-tui ships. `zig build gui -Dgui`
installs the same files in `share/licenses/ymir/`. Both forms also ship the three icon notices listed above.
The install and release include the theme notices listed above with ymir-tui or ymir.
The Fahrenheit and Harper palette adaptations remain under CC BY-SA 4.0.

Adventure, Adventure Time, and Kibble are not included. The iTerm2-Color-Schemes
licence applies to its collection, and its per-theme list marks these three as unknown.

## Used by the build only

These packages are in `zig-pkg/` because Ghostty's build names them. No code of them goes into a ymir binary.

| Package | What it is | Licence |
| --- | --- | --- |
| translate_c 2.0.0 | the C header translation of the build | MIT |
| aro 0.0.0 | the C front end of translate_c | MIT, and the Unicode licence V3 for its Unicode data (`LICENSE-UNICODE`) |
| zigimg 0.1.0 | an image library, through vaxis | MIT |
| uucode 0.2.0 (second copy) | the copy that zf's vaxis pins | MIT |
| zlib (Ghostty `pkg/zlib`) | compression | zlib |
| highway (Ghostty `pkg/highway`) | SIMD library | Apache-2.0 or BSD-3-Clause |
| pixels (Ghostty `pkg/wuffs` test images) | 1x1 test images | CC0-1.0 |

## Flags

Each of these is not MIT, BSD, Apache, zlib or ISC, or misses a file. Read the item before a release.

- **Unicode licence (ICU 58 and later)** of the ICU headers in the tree-sitter runtime: a permissive licence that
  asks to keep the notice. The release ships it (`licenses/tree-sitter-icu-LICENSE`).
- **uucode's other licences.** Its `LICENSE.md` names two more files: `licenses/LICENSE_unicode` (the Unicode data
  in `ucd/`, under the Unicode licence V3) and `licenses/LICENSE_Bjoern_Hoehrmann` (the UTF-8 decoder in
  `src/utf8.zig`, MIT). The package holds neither file. `licenses/uucode-LICENSE_unicode` and
  `licenses/uucode-LICENSE_Bjoern_Hoehrmann` are the two files of the uucode repository at the commit Ghostty pins
  (1fb73433bba5d93366c57f23ff2e9d7939746500); the release ships them.
- **wuffs** has two licences (MIT and Apache-2.0, the user chooses). The release ships the MIT text.
- **SIL OFL 1.1** of Source Sans 3 and Source Code Pro: the fonts may be bundled with software; the licence text
  must ship with them, and the fonts must not be sold alone. `zig build gui` installs both licence files.
- **SDL** keeps the licences of code in its source tree in its `LICENSES/` folder. A `--gui` release ships only
  SDL's `LICENSE.txt`: before a `--gui` release is published, check which of that code the GUI build links.
- **SQLite** is public domain. It asks for nothing; no file ships.
- **tree-sitter-zig** has no licence file in its crate. `licenses/tree-sitter-zig-LICENSE` is the `LICENSE` of the
  grammar repository (github.com/tree-sitter-grammars/tree-sitter-zig).
- **aro**: the Unicode licence V3 for its data. Build only.
- **pixels**: CC0-1.0, a public-domain dedication. Build only, and only for Ghostty's image tests.
