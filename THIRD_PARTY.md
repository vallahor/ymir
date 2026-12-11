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
| ghostty (the `ghostty-vt` module) | 1.4.1-dev, pinned commit | ymir-tui; ymir-server on macOS and Linux (the script library's `pty.spawn`) | MIT | `LICENSE` of the package |
| uucode | 0.2.0, the copy Ghostty pins | with ghostty | MIT | `LICENSE.md` of the package |
| uucode-unicode: the Unicode data of uucode | Unicode 18.0.0 data, the copy Ghostty pins | with ghostty | Unicode licence V3 | `licenses/uucode-LICENSE_unicode` (release: `uucode-unicode-LICENSE`) |
| uucode-hoehrmann: the UTF-8 decoder of uucode | Bjoern Hoehrmann's DFA decoder | with ghostty | MIT | `licenses/uucode-LICENSE_Bjoern_Hoehrmann` (release: `uucode-hoehrmann-LICENSE`) |
| wuffs | 0.4.0-alpha.10, the copy Ghostty pins | with ghostty (the image decoders of its Kitty graphics) | MIT or Apache-2.0; ymir takes MIT | `LICENSE-MIT` of the package |
| fff (`libfff_c`) | 0.11.0 | beside ymir-server in a release | MIT | `licenses/fff-LICENSE` |
| stb_image, stb_image_resize2, stb_image_write | v2.32, v2.50, v1.18 (`server/vendor/stb/ORIGIN.md`) | ymir-server | MIT or public domain | `server/vendor/stb/LICENSE` (release: `stb_image-LICENSE`) |

A release has `ymir-server`, `ymir-tui`, and `ymir` (on Windows, `ymir-server.exe`), plus `libfff_c` and the
server and TUI licences in `licenses/`. The desktop GUI (`ymir-gui`) installs its licences (SDL3, Clay,
stb, fonts, icons, themes, and sherpa-onnx) under `share/licenses/ymir-gui/` and `share/licenses/clay/`.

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
- **SQLite** is public domain. It asks for nothing; no file ships.
- **tree-sitter-zig** has no licence file in its crate. `licenses/tree-sitter-zig-LICENSE` is the `LICENSE` of the
  grammar repository (github.com/tree-sitter-grammars/tree-sitter-zig).
- **aro**: the Unicode licence V3 for its data. Build only.
- **pixels**: CC0-1.0, a public-domain dedication. Build only, and only for Ghostty's image tests.
