# Reference draw rounding: current-head checks

`bb6344e` applies a 0.5 pt tolerance to each of x, y, width and height in `draw_rect`. The reference prints those fields separately at `a0301b53d:src/gui/app_headless.odin:1227–1228`. Measured raster boundaries and exact layout/restoration checks still use `rect` and its original edge comparison. No old pins were rerun or rescored.

| Owner head at request | Region | Pass | Fail |
|---|---|---:|---:|
| [Timeline `d7bc773`](d7bc773.txt) | Tabs | 9 | 2 |
| `d7bc773` | Bubble | 16 | 1 |
| `d7bc773` | Work | 28 | 2 |
| `d7bc773` | Rich reply | 49 | 4 |
| [Sidebar `4d09f6a`](4d09f6a.txt) | Sidebar | 34 | 14 |
| [Diff `7722ed2`](7722ed2.txt) | Diff | 111 | 0 |

`work-read-rect` (y=219.5, h=21.5), `rich.bullet-1-run` (343.5, 21.5) and `rich.call-2-run` (467.5, 19.5) all passed. The regression test also passed: it distinguishes the dump comparison from the raster comparison, and rejects an incorrect width even if an x offset cancels it at the right edge. The timeline and sidebar test executables exited 1 on the remaining failed-count checks. Diff exited 0. This is not a full visual acceptance gate.

The three files retain the complete test-runner output, full candidate SHA, oracle SHA, process exit, and hashes of the test executable and scene inputs. Each ran in a private checkout with Zig 0.17.1, Debug, `-j1`, and its own candidate production modules. Only the region inspection modules were copied from the audit. The private build selected the region names listed here (plus `oracle rounding:` on the timeline head), installed the filtered test executable, and ran it directly to capture output from both passing and failing tests. No additional GUI captures were taken.
