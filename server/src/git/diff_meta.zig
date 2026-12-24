//! Unified diff file metadata and test-file classification.
//!
//! `parse_diff_files` walks unified `git diff` headers (`diff --git a/... b/...`) and extracts
//! each file's path, old path (for renames), change status (`VcsFileStatus`), `is_test` flag,
//! and added/deleted line counts.
//! `is_test_file` classifies test and test-support paths by naming convention; generated files
//! and lockfiles are never tests.

const std = @import("std");
const protocol = @import("../wire/protocol.zig");

const GENERATED_FILES = [_][]const u8{
    "bun.lock",           "bun.lockb",    "cargo.lock",          "composer.lock",
    "deno.lock",          "flake.lock",   "gemfile.lock",        "go.sum",
    "gradle.lockfile",    "mix.lock",     "npm-shrinkwrap.json", "package-lock.json",
    "packages.lock.json", "pipfile.lock", "pnpm-lock.yaml",      "podfile.lock",
    "poetry.lock",        "pubspec.lock", "uv.lock",             "yarn.lock",
};

const GENERATED_ENDS = [_][]const u8{
    ".g.dart", ".pb.go",  "_pb2.py",  "_pb2_grpc.py", ".pb.cc",
    ".pb.h",   ".min.js", ".min.css", ".js.map",      ".css.map",
};

const GENERATED_DIRS = [_][]const u8{ "__generated__", "generated" };

const MOCK_WORDS = [_][]const u8{
    "mock", "mocks", "fixture", "fixtures", "stub", "stubs", "fake", "fakes",
};

const MOCK_DIRS = [_][]const u8{
    "__fixtures__", "__mocks__", "__snapshots__", "fakes", "fixture",
    "fixtures",     "mock",      "mocks",         "stubs", "testdata",
};

const TEST_DIRS = [_][]const u8{
    "__tests__", "__test__", "cypress", "e2e", "spec", "specs", "test", "tests",
};

const LANGUAGE_TEST_GLOBS = [_][]const u8{
    "jest.setup.*", "vitest.setup.*", "test_?*.py",    "conftest.py",
    "*Test.m",      "*Tests.m",       "*Spec.m",       "*Test.swift",
    "*Tests.swift", "*Spec.swift",    "*Test.cs",      "*Tests.cs",
    "*Spec.cs",     "*Test.java",     "*Tests.java",   "*Spec.java",
    "*Test.kt",     "*Tests.kt",      "*Spec.kt",      "*Test.kts",
    "*Tests.kts",   "*Spec.kts",      "*Test.scala",   "*Tests.scala",
    "*Spec.scala",  "*Test.groovy",   "*Tests.groovy", "*Spec.groovy",
    "*Test.php",    "*Tests.php",     "*Spec.php",
};

/// Parses unified `git diff` text into per-file metadata entries.
pub fn parse_diff_files(
    arena: std.mem.Allocator,
    diff_text: []const u8,
) std.mem.Allocator.Error![]const protocol.VcsDiffFile {
    if (diff_text.len == 0) return &.{};
    var list: std.ArrayList(protocol.VcsDiffFile) = .empty;
    var current: ?protocol.VcsDiffFile = null;
    var in_hunk = false;

    var lines = std.mem.splitScalar(u8, diff_text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            if (current) |entry| {
                var finished = entry;
                finished.is_test = is_test_file(finished.path);
                try list.append(arena, finished);
            }
            const parsed = parse_diff_git_header(line);
            current = .{
                .path = parsed.dst,
                .old_path = if (!std.mem.eql(u8, parsed.src, parsed.dst)) parsed.src else null,
                .status = .modified,
            };
            in_hunk = false;
            continue;
        }
        if (current == null) continue;
        if (std.mem.startsWith(u8, line, "@@ ")) {
            in_hunk = true;
            continue;
        }
        if (!in_hunk) {
            if (std.mem.startsWith(u8, line, "new file mode ")) {
                current.?.status = .added;
                current.?.old_path = null;
            } else if (std.mem.startsWith(u8, line, "deleted file mode ")) {
                current.?.status = .deleted;
                current.?.old_path = null;
            } else if (std.mem.startsWith(u8, line, "rename from ")) {
                current.?.status = .renamed;
                current.?.old_path = line["rename from ".len..];
            } else if (std.mem.startsWith(u8, line, "rename to ")) {
                current.?.status = .renamed;
                current.?.path = line["rename to ".len..];
            } else if (std.mem.startsWith(u8, line, "--- ")) {
                const src = strip_prefix(line["--- ".len..], "a/");
                if (std.mem.eql(u8, src, "/dev/null")) {
                    current.?.status = .added;
                    current.?.old_path = null;
                }
            } else if (std.mem.startsWith(u8, line, "+++ ")) {
                // Git ends a name that has a space with a tab.
                const dst = strip_prefix(std.mem.trimEnd(u8, line["+++ ".len..], "\t"), "b/");
                if (std.mem.eql(u8, dst, "/dev/null")) {
                    current.?.status = .deleted;
                } else if (dst.len > 0) {
                    current.?.path = dst;
                }
            }
            continue;
        }
        if (line.len == 0) continue;
        switch (line[0]) {
            '+' => current.?.added += 1,
            '-' => current.?.deleted += 1,
            else => {},
        }
    }
    if (current) |entry| {
        var finished = entry;
        finished.is_test = is_test_file(finished.path);
        try list.append(arena, finished);
    }
    return list.items;
}

const HeaderPaths = struct { src: []const u8, dst: []const u8 };

fn parse_diff_git_header(line: []const u8) HeaderPaths {
    const rest = line["diff --git ".len..];
    // Standard format from `--src-prefix=a/ --dst-prefix=b/`: `a/<src> b/<dst>`.
    if (std.mem.find(u8, rest, " b/")) |split| {
        const src = strip_prefix(rest[0..split], "a/");
        const dst = rest[split + 3 ..];
        return .{ .src = src, .dst = dst };
    }
    if (std.mem.findScalar(u8, rest, ' ')) |split| {
        return .{
            .src = strip_prefix(rest[0..split], "a/"),
            .dst = strip_prefix(rest[split + 1 ..], "b/"),
        };
    }
    return .{ .src = strip_prefix(rest, "a/"), .dst = strip_prefix(rest, "b/") };
}

fn strip_prefix(text: []const u8, prefix: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else text;
}

/// Replaces invalid UTF-8 bytes with `?` so a path is safe in JSON strings.
fn sanitize_utf8_path(
    arena: std.mem.Allocator,
    raw: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return raw;
    const copy = try arena.dupe(u8, raw);
    for (copy) |*byte| {
        if (byte.* >= 0x80) byte.* = '?';
    }
    return copy;
}

/// Parses `git diff-index --numstat -z -M` output and appends every entry whose path is not in
/// `kept` to `out`, up to `omitted_max`. Stops cleanly on any incomplete trailing record.
pub fn parse_numstat_z(
    arena: std.mem.Allocator,
    data: []const u8,
    kept: []const protocol.VcsDiffFile,
    out: *std.ArrayList(protocol.VcsDiffOmitted),
    omitted_max: usize,
) std.mem.Allocator.Error!void {
    if (data.len == 0 or out.items.len >= omitted_max) return;
    var seen: std.hash_map.String(void) = .empty;
    try seen.ensureTotalCapacity(arena, @intCast(kept.len));
    for (kept) |file| seen.putAssumeCapacity(file.path, {});

    var offset: usize = 0;
    while (offset < data.len and out.items.len < omitted_max) {
        const tab1 = std.mem.findScalarPos(u8, data, offset, '\t') orelse break;
        const added_str = data[offset..tab1];
        const tab2 = std.mem.findScalarPos(u8, data, tab1 + 1, '\t') orelse break;
        const removed_str = data[tab1 + 1 .. tab2];
        var pos = tab2 + 1;
        if (pos >= data.len) break;

        var raw_path: []const u8 = "";
        var raw_old: ?[]const u8 = null;
        if (data[pos] == 0) {
            // Rename or copy under `-z`: empty path followed by `old\0new\0`.
            pos += 1;
            const end_old = std.mem.findScalarPos(u8, data, pos, 0) orelse break;
            raw_old = data[pos..end_old];
            pos = end_old + 1;
            const end_new = std.mem.findScalarPos(u8, data, pos, 0) orelse break;
            raw_path = data[pos..end_new];
            pos = end_new + 1;
        } else {
            const end_path = std.mem.findScalarPos(u8, data, pos, 0) orelse break;
            raw_path = data[pos..end_path];
            pos = end_path + 1;
        }
        offset = pos;
        if (raw_path.len == 0) continue;

        const path = try sanitize_utf8_path(arena, raw_path);
        if (seen.contains(path)) continue;
        const old_path = if (raw_old) |old| try sanitize_utf8_path(arena, old) else null;

        const binary = std.mem.eql(u8, added_str, "-") and std.mem.eql(u8, removed_str, "-");
        const added: i64 = if (binary) 0 else std.fmt.parseInt(i64, added_str, 10) catch 0;
        const removed: i64 = if (binary) 0 else std.fmt.parseInt(i64, removed_str, 10) catch 0;
        try out.append(arena, .{
            .path = path,
            .old_path = old_path,
            .added = added,
            .removed = removed,
            .binary = binary,
            .is_test = is_test_file(path),
        });
    }
}

/// True when `path` is a test or test-support file (mocks, fixtures, snapshots) by naming
/// convention. Generated files and lockfiles return false.
pub fn is_test_file(path: []const u8) bool {
    const base = base_name(path);
    if (base.len == 0) return false;

    // Generated files, suffixes and directories are never tests.
    if (in_set_ci(base, &GENERATED_FILES)) return false;
    if (std.mem.find(u8, base, ".generated.") != null) return false;
    if (std.mem.find(u8, base, ".gen.") != null) return false;
    if (has_dir_in(path, &GENERATED_DIRS)) return false;
    for (GENERATED_ENDS) |suffix| {
        if (std.mem.endsWith(u8, base, suffix)) return false;
    }

    const dot = split_ext(base);

    // Mocks, fixtures, stubs, fakes and snapshots.
    if (std.mem.endsWith(u8, base, ".snap")) return true;
    if (dot != null and stem_word_exact(dot.?.stem, '.', &MOCK_WORDS)) return true;
    if (has_dir_in(path, &MOCK_DIRS)) return true;
    for (MOCK_WORDS) |word| {
        if (!std.mem.startsWith(u8, base, word)) continue;
        if (base.len == word.len) return true;
        const next = base[word.len];
        if (next == '-' or next == '_' or next == '.' or (next >= 'A' and next <= 'Z')) return true;
    }

    // Test file names and language test globs.
    if (dot) |parts| {
        if (stem_word_ci(parts.stem, '.', &.{ "test", "spec", "e2e" })) return true;
        if (stem_word_ci(parts.stem, '_', &.{ "test", "spec" })) return true;
        if (matches_language_test_glob(base)) return true;
    }
    if (is_android_instrumentation_manifest(path, base)) return true;
    return has_dir_in(path, &TEST_DIRS);
}

const StemExt = struct { stem: []const u8, ext: []const u8 };

fn split_ext(name: []const u8) ?StemExt {
    const i = std.mem.findScalarLast(u8, name, '.') orelse return null;
    if (i == name.len - 1) return null;
    return .{ .stem = name[0..i], .ext = name[i + 1 ..] };
}

fn base_name(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    var start = end;
    while (start > 0 and path[start - 1] != '/' and path[start - 1] != '\\') start -= 1;
    return path[start..end];
}

fn has_dir_in(path: []const u8, set: []const []const u8) bool {
    var start: usize = 0;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] == '/' or path[i] == '\\') {
            const seg = path[start..i];
            if (seg.len > 0 and in_set_ci(seg, set)) return true;
            start = i + 1;
        }
    }
    return false;
}

fn is_android_instrumentation_manifest(path: []const u8, base: []const u8) bool {
    if (!std.ascii.eqlIgnoreCase(base, "AndroidManifest.xml")) return false;
    const prefix = "androidtest";
    var start: usize = 0;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] == '/' or path[i] == '\\') {
            const seg = path[start..i];
            if (seg.len >= prefix.len and std.ascii.eqlIgnoreCase(seg[0..prefix.len], prefix)) {
                return true;
            }
            start = i + 1;
        }
    }
    return false;
}

fn in_set_ci(word: []const u8, set: []const []const u8) bool {
    for (set) |candidate| {
        if (std.ascii.eqlIgnoreCase(word, candidate)) return true;
    }
    return false;
}

fn stem_word_exact(stem: []const u8, sep: u8, words: []const []const u8) bool {
    const i = std.mem.findScalarLast(u8, stem, sep) orelse return false;
    const tail = stem[i + 1 ..];
    for (words) |w| {
        if (std.mem.eql(u8, tail, w)) return true;
    }
    return false;
}

fn stem_word_ci(stem: []const u8, sep: u8, words: []const []const u8) bool {
    const i = std.mem.findScalarLast(u8, stem, sep) orelse return false;
    return in_set_ci(stem[i + 1 ..], words);
}

fn matches_language_test_glob(name: []const u8) bool {
    var lower_buf: [512]u8 = undefined;
    const has_lower = name.len <= lower_buf.len;
    const lower: []const u8 = if (has_lower) blk: {
        std.ascii.lowerString(lower_buf[0..name.len], name);
        break :blk lower_buf[0..name.len];
    } else "";
    for (LANGUAGE_TEST_GLOBS) |pattern| {
        if (glob_match(pattern, name)) return true;
        if (has_lower and glob_match(pattern, lower)) return true;
    }
    return false;
}

/// Simple `*` / `?` glob matcher without backtracking blowup.
fn glob_match(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;
    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_p = pi;
            pi += 1;
            star_t = ti;
        } else if (star_p) |sp| {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else {
            return false;
        }
    }
    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
    return pi == pattern.len;
}

const testing = std.testing;

// reference: src/diff/diff_test.odin:265
test "diff_meta: is_test_file matches reference classifier" {
    const yes = [_][]const u8{
        "src/a.test.ts",           "src/a.spec.tsx",  "pkg/foo_test.go",
        "src/diff/diff_test.odin", "tests/x.py",      "test_foo.py",
        "conftest.py",             "FooTest.java",    "__mocks__/x.js",
        "a/__snapshots__/b.snap",  "mock-server.ts",  "x.fixtures.json",
        "e2e/login.ts",            "vitest.setup.ts",
    };
    const no = [_][]const u8{
        "src/app.ts",          "Latest.java",        "package-lock.json",
        "generated/a_test.go", "src/test.ts",        "contest.py",
        "a.min.js",            "src/mockingbird.ts",
    };
    for (yes) |path| try testing.expect(is_test_file(path));
    for (no) |path| try testing.expect(!is_test_file(path));
}

test "diff_meta: android instrumentation manifests classify as tests" {
    const yes = [_][]const u8{
        "androidTest/AndroidManifest.xml",
        "src/androidTest/AndroidManifest.xml",
        "app/src/androidTestDebug/AndroidManifest.xml",
        "app/src/androidTestRelease/AndroidManifest.xml",
        "app\\src\\androidTest\\AndroidManifest.xml",
    };
    const no = [_][]const u8{
        "src/main/AndroidManifest.xml",
        "app/src/debug/AndroidManifest.xml",
        "AndroidManifest.xml",
        "generated/androidTest/AndroidManifest.xml",
    };
    for (yes) |path| try testing.expect(is_test_file(path));
    for (no) |path| try testing.expect(!is_test_file(path));
}

// no reference test: git grep -n 'VcsDiffFile' a0301b53d -- src (new wire diff metadata)
test "diff_meta: parse_diff_files extracts added, modified, deleted, renamed and is_test" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const diff =
        \\diff --git a/src/new_test.zig b/src/new_test.zig
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/src/new_test.zig
        \\@@ -0,0 +1,2 @@
        \\+const x = 1;
        \\+const y = 2;
        \\diff --git a/src/app.zig b/src/app.zig
        \\--- a/src/app.zig
        \\+++ b/src/app.zig
        \\@@ -1,2 +1,2 @@
        \\-old
        \\+new
        \\ context
        \\diff --git a/src/gone.zig b/src/gone.zig
        \\deleted file mode 100644
        \\--- a/src/gone.zig
        \\+++ /dev/null
        \\@@ -1,1 +0,0 @@
        \\-bye
        \\diff --git a/src/old.zig b/src/moved.zig
        \\similarity index 100%
        \\rename from src/old.zig
        \\rename to src/moved.zig
        \\
    ;
    const files = try parse_diff_files(arena_state.allocator(), diff);
    try testing.expectEqual(@as(usize, 4), files.len);

    try testing.expectEqualStrings("src/new_test.zig", files[0].path);
    try testing.expectEqual(protocol.VcsFileStatus.added, files[0].status);
    try testing.expect(files[0].is_test);
    try testing.expectEqual(@as(i64, 2), files[0].added);
    try testing.expectEqual(@as(i64, 0), files[0].deleted);

    try testing.expectEqualStrings("src/app.zig", files[1].path);
    try testing.expectEqual(protocol.VcsFileStatus.modified, files[1].status);
    try testing.expect(!files[1].is_test);
    try testing.expectEqual(@as(i64, 1), files[1].added);
    try testing.expectEqual(@as(i64, 1), files[1].deleted);

    try testing.expectEqualStrings("src/gone.zig", files[2].path);
    try testing.expectEqual(protocol.VcsFileStatus.deleted, files[2].status);
    try testing.expectEqual(@as(i64, 0), files[2].added);
    try testing.expectEqual(@as(i64, 1), files[2].deleted);

    try testing.expectEqualStrings("src/moved.zig", files[3].path);
    try testing.expectEqualStrings("src/old.zig", files[3].old_path.?);
    try testing.expectEqual(protocol.VcsFileStatus.renamed, files[3].status);
}

// no reference test: Git ends a `---` or `+++` name that has a space with a tab
test "diff_meta: a path with a space has no tab from the +++ line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const diff = "diff --git a/my file.zig b/my file.zig\n" ++
        "--- a/my file.zig\t\n+++ b/my file.zig\t\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git a/big.txt b/moved big.txt\nsimilarity index 90%\n" ++
        "rename from big.txt\nrename to moved big.txt\n" ++
        "--- a/big.txt\n+++ b/moved big.txt\t\n@@ -1 +1,2 @@\n+zero\n one\n";
    const files = try parse_diff_files(arena_state.allocator(), diff);
    try testing.expectEqual(2, files.len);
    try testing.expectEqualStrings("my file.zig", files[0].path);
    try testing.expectEqualStrings("moved big.txt", files[1].path);
    try testing.expectEqualStrings("big.txt", files[1].old_path.?);
}

test "diff_meta: parse_numstat_z parses text, binary, rename, skips kept, and obeys cap" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw =
        "2\t1\tkept.zig\x00" ++
        "10\t4\tsrc/big.zig\x00" ++
        "-\t-\tassets/bin.dat\x00" ++
        "3\t0\t\x00old_test.zig\x00new_test.zig\x00" ++
        "5\t5\textra.zig\x00";
    const kept = [_]protocol.VcsDiffFile{
        .{ .path = "kept.zig", .status = .modified, .added = 2, .deleted = 1 },
    };
    var out: std.ArrayList(protocol.VcsDiffOmitted) = .empty;
    try parse_numstat_z(arena, raw, &kept, &out, 3);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqualStrings("src/big.zig", out.items[0].path);
    try testing.expectEqual(@as(i64, 10), out.items[0].added);
    try testing.expectEqual(@as(i64, 4), out.items[0].removed);
    try testing.expect(!out.items[0].binary);
    try testing.expect(!out.items[0].is_test);

    try testing.expectEqualStrings("assets/bin.dat", out.items[1].path);
    try testing.expect(out.items[1].binary);

    try testing.expectEqualStrings("new_test.zig", out.items[2].path);
    try testing.expectEqualStrings("old_test.zig", out.items[2].old_path.?);
    try testing.expectEqual(@as(i64, 3), out.items[2].added);
    try testing.expect(out.items[2].is_test);
}
