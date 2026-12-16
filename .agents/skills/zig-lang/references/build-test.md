# build.zig and tests (Zig 0.17.1)

Read this when you write or change `build.zig`, add C sources or a library artifact, or need
more of the test API than the core gives. The test examples are compiled in
`checks/probe.zig` (`zig test checks/probe.zig`). The `build.zig` below was built once by
hand with 0.17.1 (`zig build check`, `test`, `run`, `--release=fast`), because `zig test`
cannot run a build script.

## 1. build.zig

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("lib", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{
        .name = "app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "lib", .module = mod }},
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs(); // zig build run -- a b
    b.step("run", "Run the app").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);

    // Not installed, so no binary is emitted: a fast type check.
    const check = b.addExecutable(.{ .name = "check", .root_module = exe.root_module });
    b.step("check", "Type check").dependOn(&check.step);
}
```

- A module carries the source, target, mode, imports, C sources and libraries. Artifacts
  (`addExecutable`, `addTest`, `addLibrary`) take a `root_module`.
- Type check: `zig build check`. On x86_64 Linux, `zig build check --watch -fincremental` gives
  fast incremental rebuilds (even with LLVM and C libraries). On macOS, do not pass `-fincremental`
  when C archives or build-time generator/lint executables are in the graph: MachO2 fails to link
  them (`TODO(MachO2)` in 0.17.1 / `unknown segment name '__DWARF'` in 0.18-dev) even for
  `-fno-emit-bin` check steps.
- Package management (0.18): `zig build --fork=<path>` ephemerally overrides a dependency across
  the whole tree with a local checkout without touching `build.zig.zon`; `zig build --print-tree`
  visualizes all resolved package versions and hashes; `zig build --configure` fetches needed
  packages and exits after configuration; `zig build --fetch` fetches all including lazy deps;
  `zig build --print-configuration` renders the build graph as ZON. `--zig-lib-dir` is now
  `ZIG_LIB_DIR`. Package-scoped maps live on `b.package` (`b.package.top_level_steps`,
  `b.package.named_lazy_paths`).
- Naked packages (0.18): for non-Zig tarballs/crates without `build.zig.zon`, specify `.version`
  and `.paths = .{ ... }` next to `.url` in `build.zig.zon` so Zig hashes only the needed files
  and produces named hashes (`<name>-<version>-__8AA...`) instead of `N-V-__8AA...`.
- Options: `const trace = b.option(bool, "trace", "Enable tracing") orelse false;`, then
  `const options = b.addOptions(); options.addOption(bool, "trace", trace);` and
  `mod.addOptions("build_options", options);`. Code reads `@import("build_options").trace`.
- Test fixtures (fake servers, helper binaries) stay out of the product graph. A path from
  `options.addOptionPath` makes the module depend on the step that builds the path, so put
  fixture paths in a second options set that only the test module imports. Then `zig build`
  and `zig build check` do not build the fixtures; check it with `zig build --summary new`.
- C code and libraries are module calls: `mod.addCSourceFiles(.{ .files = &.{"src/x.c"},
  .flags = &.{"-std=c11"} })`, `mod.addIncludePath(b.path("include"))`,
  `mod.linkSystemLibrary("z", .{})`, and `.link_libc = true` in the module options.
- C headers: `@cImport`, `@cInclude`, and `b.addTranslateC` are removed in 0.18. Write a small
  Zig module with explicit `extern struct` / `extern "c" fn` declarations matching the C ABI
  (or use an external `translate-c` package) and expose it via `b.createModule`.
- Library: `const lib = b.addLibrary(.{ .name = "x", .linkage = .static, .root_module = mod
  });`, `lib.installHeader(b.path("include/x.h"), "x.h");`, `b.installArtifact(lib);`. The
  rules for the exported API are in [c-abi.md](c-abi.md).
- Cross-compile: `zig build -Dtarget=x86_64-linux-gnu` (libc is included). `zig build check
  -Dtarget=...` type checks only and does not link; `zig build -Dtarget=... --prefix DIR`
  proves the link.
- A C library that the OS ships (SQLite on macOS): `linkSystemLibrary`. Where the OS has none:
  the official source release as a build.zig.zon dependency, the same version on every target.
  Bind the C functions by hand with their exact C signatures. Read the library's build flags
  that change behavior (the macOS SQLite is built with `SQLITE_THREADSAFE=2`: open connections
  in full mutex mode when threads share them).
- Pin the compiler: `.minimum_zig_version = "0.17.1"` in build.zig.zon.

## 2. Tests

```zig
test "list keeps order" {
    const gpa = std.testing.allocator; // fails the test on a leak or a double free
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    try std.testing.expectEqual(1, list.items.len);
}

fn build_list(gpa: std.mem.Allocator, n: u32) !void {
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    for (0..n) |i| try list.append(gpa, @intCast(i));
}

test "every allocation failure is handled" {
    const gpa = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(gpa, build_list, .{@as(u32, 20)});
}
```

- A test runs only when its file is reached from the test root: reference every file that has
  tests in a `test` block of the root (`_ = @import("x.zig");`), and check that a new file's
  tests appear in `zig build test --summary all`.
- `expectEqual(expected, actual)`: expected first; a literal takes the type of `actual`
  (`expectEqual(3, count)`).
  Also `expectEqualStrings`, `expectEqualSlices`, `expectError`, `expectFmt`.
- Files: `std.testing.io` and `var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();`, then
  `tmp.dir`.
- Fuzz: `try std.testing.fuzz(context, test_one, .{});` with `fn test_one(context: C, smith:
  *std.testing.Smith) anyerror!void`; take input with `smith.slice(&buffer)`. Run with
  `zig build test --fuzz`; a plain test run executes it once.
- Run: `zig build test --summary all`; add `--test-timeout 30s` for tests that can hang. One
  file: `zig test src/file.zig`, also with `-OReleaseFast` for a fast path.
- `zig test` prints the log lines of earlier tests under the next failure block. A warning
  under a failed test is not its cause until you see the earlier test that wrote it.
- The runner runs the tests of one binary in sequence. The build runs the binaries in
  parallel and caches a passed run: no rerun without a change.
- Error paths that are not allocations, and the reference test for a fast path:
  [style-safety.md](style-safety.md) section 4 and [simd-parsing.md](simd-parsing.md)
  section 5.

## 3. The build cache

- Two caches: the local one, `.zig-cache/` in the project (or worktree), and the global one,
  `~/.cache/zig`, shared by every project. Add `.zig-cache/` and `zig-out/` to `.gitignore`.
- Move them with `zig build --cache-dir <dir>` or `ZIG_LOCAL_CACHE_DIR`, and
  `ZIG_GLOBAL_CACHE_DIR` (no flag for the global cache in 0.17.1).
- Measure a clean build with empty caches, without deleting the shared ones:
  `ZIG_GLOBAL_CACHE_DIR=/tmp/zc-g zig build --cache-dir /tmp/zc-l -Doptimize=ReleaseFast`.
- Zig never prunes its caches and has no clean command. Deleting them is safe: the next build
  recompiles. `zig build --summary new` shows only the steps that did not come from the cache.
- Never run `zig fetch <url>` with the shared global cache: it can store the archive with its
  top folder, and a later worktree then fails with "hash mismatch". Fill `zig-pkg/` with
  `zig build --configure` (needed deps only) or `zig build --fetch` (includes lazy deps). Compute
  naked package hashes with `.version` + `.paths` by omitting `.hash` and running `zig build --fetch`.
- Each git worktree has its own `.zig-cache/` and `zig-out/` (often hundreds of MB). Delete them
  before you remove a finished worktree; on macOS run the `rm -rf` in the background, because
  it can take minutes.
- An empty `ZIG_GLOBAL_CACHE_DIR` or `ZIG_LOCAL_CACHE_DIR` puts the cache (`b/ h/ o/ z/ tmp/`) in
  the current folder. Set them only to a path you checked is not empty; `zig env` prints ZON,
  not JSON.
- `[ymir]` `zig fetch` with the shared cache stores `p/<hash>.tar.gz` with the archive's top
  folder kept, so each later worktree with an empty `zig-pkg/` unpacks it to a different hash.
  When "hash mismatch" comes, delete `~/.cache/zig/p/<hash>.tar.gz` (the declared hash) and
  fetch again.
- `[ymir]` `zig-pkg/` is fetched again in each worktree (Ghostty with its dependencies: about
  260 MB). Delete it with `.zig-cache/` and `zig-out/` before the worktree cleanup.
- `[ymir]` The clean-fetch build, as a new user builds: an export of the branch, an empty
  `zig-pkg/` and an empty private global cache, `zig build check`; then a second run with an
  empty `zig-pkg/` and the same cache.

## Sources

- Zig std: `Build.zig`, `Build/Module.zig`, `Build/Step/Compile.zig`, `Build/Step/Run.zig`,
  `testing.zig`, `testing/Smith.zig`.
