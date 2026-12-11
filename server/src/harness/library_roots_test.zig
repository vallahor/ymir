const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Harness = @import("harness.zig");
const catalog = @import("catalog.zig");
const Scout = @import("../scout/tool.zig").Scout;
const DiskTree = @import("../scout/tree.zig").DiskTree;
const LineFinder = @import("../scout/line_finder.zig").LineFinder;
const SystemClock = @import("../clock.zig").SystemClock;

const FixtureError = Allocator.Error || Io.Dir.CreateDirPathError || Io.Dir.WriteFileError;
const Fixture = struct {
    tmp: testing.TmpDir,
    memory: std.heap.ArenaAllocator,
    base: []const u8,
    clock: SystemClock,
    harness: Harness,
    stop: std.atomic.Value(bool) = .init(false),

    const InitError = Allocator.Error || Io.Dir.RealPathFileAllocError ||
        Io.Dir.CreateDirPathError || error{SystemResources};

    fn init(fixture: *Fixture, bash: bool) InitError!void {
        const io = testing.io;
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.memory = .init(testing.allocator);
        errdefer fixture.memory.deinit();
        fixture.base = try fixture.tmp.dir.realPathFileAlloc(io, ".", fixture.arena());
        try fixture.tmp.dir.createDirPath(io, "project");
        fixture.clock = .init(io);
        fixture.stop = .init(false);
        try fixture.harness.init(.{
            .gpa = testing.allocator,
            .io = io,
            .clock = fixture.clock.clock(),
            .guard = .{ .kind = .passthrough, .available = false },
            .profiles = &.{null},
            .root = try fixture.path("project"),
            .env = &.{ "PATH=/usr/bin:/bin", "LC_ALL=C" },
            .spill_dir = try fixture.path("spill"),
            .bash = if (bash) "/bin/bash" else "",
        });
    }

    fn deinit(fixture: *Fixture) void {
        fixture.harness.deinit();
        fixture.memory.deinit();
        fixture.tmp.cleanup();
        fixture.* = undefined;
    }

    fn arena(fixture: *Fixture) Allocator {
        return fixture.memory.allocator();
    }

    fn path(fixture: *Fixture, relative: []const u8) Allocator.Error![]const u8 {
        return std.fs.path.join(fixture.arena(), &.{ fixture.base, relative });
    }

    fn put(fixture: *Fixture, file: []const u8, data: []const u8) FixtureError!void {
        try fixture.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(file).?);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = data });
    }

    fn call(fixture: *Fixture, kind: catalog.Kind, args: []const u8) catalog.Result {
        return fixture.harness.run(fixture.arena(), kind, args, true, &fixture.stop, .script);
    }

    fn call_text(fixture: *Fixture, kind: catalog.Kind, args: []const u8) catalog.Result {
        return fixture.harness.run(fixture.arena(), kind, args, false, &fixture.stop, .script);
    }
};

fn has(text: []const u8, want: []const u8) error{TestUnexpectedResult}!void {
    if (std.mem.find(u8, text, want) != null) return;
    std.debug.print("wanted {q} in:\n{s}\n", .{ want, text });
    return error.TestUnexpectedResult;
}

fn allow(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error![]const u8 {
    return "";
}

fn deny(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error![]const u8 {
    return "reads it (test lock)";
}

const MoveRoot = struct {
    dir: Io.Dir,
    swapped: bool = false,

    fn check(context: *anyopaque, _: Allocator, _: []const u8) Allocator.Error![]const u8 {
        const state: *MoveRoot = @ptrCast(@alignCast(context));
        if (state.swapped) return "";
        state.dir.rename("lib", state.dir, "old", testing.io) catch return "cannot move root";
        state.dir.rename("other", state.dir, "lib", testing.io) catch return "cannot replace root";
        state.swapped = true;
        return "";
    }
};

test "library roots: a replacement during admission cannot supply returned bytes" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.put("project/.ymir/roots.json", "{\"roots\":{\"lib\":\"../lib\"}}");
    try fixture.put("lib/a.txt", "original\n");
    try fixture.put("other/a.txt", "replacement\n");
    var state: MoveRoot = .{ .dir = fixture.tmp.dir };
    fixture.harness.library_roots.scope = .{ .context = &state, .check = MoveRoot.check };
    const result = fixture.call(.read, "{\"path\":\"lib:a.txt\",\"raw\":true}");
    try testing.expect(state.swapped);
    try testing.expect(result.failed);
    try testing.expectEqualStrings("cannot read lib:a.txt: Permission_Denied", result.text);
}

test "library roots: only the outside user file can run a command" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.put("lib/a.txt", "root bytes\n");
    const data = try std.json.Stringify.valueAlloc(fixture.arena(), .{ .roots = .{
        .mine = .{ .command = .{ "/usr/bin/printf", "%s\n", try fixture.path("lib") } },
    } }, .{});
    try fixture.put("settings/roots.json", data);
    try fixture.put("project/roots.json", data);
    const roots = &fixture.harness.library_roots;
    roots.set_file(try fixture.path("settings/roots.json"));
    const admitted = fixture.call(.read, "{\"path\":\"mine:a.txt\",\"raw\":true}");
    try testing.expect(!admitted.failed);
    try testing.expectEqualStrings("root bytes\n", admitted.text);
    roots.set_file(try fixture.path("project/roots.json"));
    const refused = fixture.call(.read, "{\"path\":\"mine:a.txt\",\"raw\":true}");
    try testing.expect(refused.failed);
    try has(refused.text, "a file in the project may not run commands");
    try testing.expect(std.mem.find(u8, refused.text, "root bytes") == null);

    try fixture.tmp.dir.hardLink(
        "settings/roots.json",
        fixture.tmp.dir,
        "project/linked.json",
        testing.io,
        .{},
    );
    roots.set_file(try fixture.path("settings/roots.json"));
    const linked = fixture.call(.read, "{\"path\":\"mine:a.txt\",\"raw\":true}");
    try testing.expect(linked.failed);
    try testing.expect(std.mem.find(u8, linked.text, "root bytes") == null);
}

test "library roots: a build collection supplies logical paths to the path tools" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.put("shared/fmt/fmt.zig", "pub fn shout() void {}\n");
    try fixture.put("project/build.sh", "build src -collection:shared=../shared\n");
    try fixture.put("project/src/main.zig", "const fmt = @import(\"shared:fmt\");\n");
    const listing = fixture.call(.ls, "{\"path\":\":\"}");
    try testing.expect(!listing.failed);
    try has(listing.text, "shared: ");
    try has(listing.text, "(build file: build.sh)");
    const read = fixture.call(.read, "{\"path\":\"shared:fmt/fmt.zig\"}");
    try testing.expect(!read.failed);
    try has(read.text, "pub fn shout() void {}");
    try has(read.details_json, "\"path\":\"shared:fmt/fmt.zig\"");
    const literal = try fixture.path("shared/fmt/fmt.zig");
    try fixture.put("shared/literal.txt", literal);
    const raw = fixture.call(.read, "{\"path\":\"shared:literal.txt\",\"raw\":true}");
    try testing.expect(!raw.failed);
    try testing.expectEqualStrings(literal, raw.text);
    const symbol = fixture.call_text(
        .read,
        "{\"path\":\"shared:fmt/fmt.zig\",\"symbol\":\"shout\"}",
    );
    try testing.expect(!symbol.failed);
    try has(symbol.text, "shout");
    try has(symbol.text, "shared:fmt/fmt.zig");
    const outline = fixture.call_text(.read, "{\"path\":\"shared:fmt\",\"outline\":true}");
    try testing.expect(!outline.failed);
    try has(outline.text, "shout");
    const grep = fixture.call(.grep, "{\"pattern\":\"shout\",\"path\":\"shared:\"}");
    try testing.expect(!grep.failed);
    try has(grep.text, "shared:fmt/fmt.zig");
    try testing.expect(std.mem.find(u8, grep.text, try fixture.path("shared")) == null);
    const find = fixture.call(.find, "{\"pattern\":\"*.zig\",\"path\":\"shared:\"}");
    try testing.expect(!find.failed);
    try has(find.text, "\"shared:fmt/\"[1]: fmt.zig");
    const ls = fixture.call(.ls, "{\"path\":\"shared:fmt\"}");
    try testing.expect(!ls.failed);
    try has(ls.text, "fmt.zig");
    var root = try fixture.tmp.dir.openDir(testing.io, "project", .{});
    defer root.close(testing.io);
    var disk: DiskTree = .{ .io = testing.io, .root = root };
    var tree = disk.tree();
    tree.checkout = fixture.harness.context.root;
    var finder: LineFinder = .{};
    var scout: Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = finder.finder(),
        .store = null,
        .session = "roots",
        .library_roots = &fixture.harness.library_roots,
        .read_scope = .{ .context = &fixture, .check = allow },
    };
    const request =
        \\{"path":"shared:","queries":[{"id":"s","op":"symbols","symbol":"shout"}]}
    ;
    const scouted = try scout.call(fixture.arena(), request, true);
    try testing.expect(!scouted.failed);
    try has(scouted.text, "shout");
    try has(scouted.text, "shared:fmt/fmt.zig");
    const missing = fixture.call(.read, "{\"path\":\"shared:fmt/none.zig\"}");
    try testing.expect(missing.failed);
    try has(missing.text, "shared:fmt/none.zig");
}

test "library roots: site packages, dependencies, settings and bash supply roots" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    try fixture.put("project/pyproject.toml", "[project]\nname = \"p\"\n");
    try fixture.put(
        "project/.venv/lib/python3.12/site-packages/req/__init__.py",
        "def get(url):\n    pass\n",
    );
    try fixture.put("util/util.go", "package util\n\nfunc Helper() {}\n");
    try fixture.put("project/go.mod", "module example.com/app\n\n" ++
        "replace example.com/util => ../util\n");
    try fixture.put("zdeps/lib.zig", "pub fn zag() void {}\n");
    try fixture.put("vend/v.zig", "pub fn vee() void {}\n");
    try fixture.put("learnt/deep/l.zig", "pub fn ell() void {}\n");
    try fixture.put("project/build.zig.zon", ".{ .dependencies = .{ .z = .{ .path = " ++
        "\"../zdeps\" } } }\n");
    try fixture.put("project/.ymir/roots.json", "{\"roots\":{\"vendored\":\"../vend\"}}");
    const py_list = fixture.call(.ls, "{\"path\":\":\"}");
    try testing.expect(!py_list.failed);
    try has(py_list.text, "site: .venv/lib/python3.12/site-packages (built-in)");
    const py_grep = fixture.call(.grep, "{\"pattern\":\"def get\",\"path\":\"site:\"}");
    try testing.expect(!py_grep.failed);
    try has(py_grep.text, "site:req/__init__.py");
    const go_grep = fixture.call(.grep, "{\"pattern\":\"func Helper\",\"path\":\"util:\"}");
    try testing.expect(!go_grep.failed);
    try has(go_grep.text, "util:util.go");
    const go_read = fixture.call(.read, "{\"path\":\"util:util.go\"}");
    try testing.expect(!go_read.failed);
    try has(go_read.text, "func Helper()");
    const zig_read = fixture.call(.read, "{\"path\":\"zdeps:lib.zig\"}");
    try testing.expect(!zig_read.failed);
    try has(zig_read.text, "pub fn zag");
    const config = fixture.call(.read, "{\"path\":\"vendored:v.zig\"}");
    try testing.expect(!config.failed);
    try has(config.text, "pub fn vee");
    const bash = fixture.call(.bash, try fixture.arena().print(
        "{{\"command\":\"grep -rn ell {s}\"}}",
        .{try fixture.path("learnt/deep")},
    ));
    try testing.expect(!bash.failed);
    const list = fixture.call(.ls, "{\"path\":\":\"}");
    try testing.expect(!list.failed);
    try has(list.text, "zdeps: ");
    try has(list.text, "vendored: ");
    try has(list.text, "(config: .ymir/roots.json)");
    try has(list.text, "deep: ");
    try has(list.text, "(learned)");
    const learned = fixture.call(.grep, "{\"pattern\":\"ell\",\"path\":\"deep:\"}");
    try testing.expect(!learned.failed);
    try has(learned.text, "deep:l.zig");
    // The guide gives the Root hint; the bash result carries none.
    try testing.expectEqualStrings("", bash.nav);
    try testing.expectEqualStrings(
        "text(grep{pattern=[=[ell]=], path=\"deep:\"})",
        try fixture.harness.root_hint(fixture.arena(), try fixture.arena().print(
            "grep -rn ell {s}",
            .{try fixture.path("learnt/deep")},
        )),
    );
    // A path under the root that does not exist gets none: its call would fail.
    try testing.expectEqualStrings("", try fixture.harness.root_hint(
        fixture.arena(),
        try fixture.arena().print("ls {s}", .{try fixture.path("learnt/deep/missing")}),
    ));
}

test "library roots: glob and listing stop at an aggregate entry limit" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const config = "{\"roots\":{\"globbed\":{\"glob\":[\"../lib/*/*/root\"]}," ++
        "\"known\":\"../lib\"}}";
    try fixture.put("project/.ymir/roots.json", config);
    try fixture.put("lib/branch/leaf/root/answer.txt", "answer\n");
    const before = fixture.call(.read, "{\"path\":\"globbed:answer.txt\",\"raw\":true}");
    try testing.expect(!before.failed);
    try testing.expectEqualStrings("answer\n", before.text);
    for (0..4000) |index| {
        var buffer: [32]u8 = undefined;
        const path = try std.mem.print(&buffer, "lib/empty-{d}", .{index});
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
    }
    // Change the source stamp to make the same receiver discover the roots again.
    try fixture.put("project/.ymir/roots.json", config ++ "\n");
    const after = fixture.call(.read, "{\"path\":\"globbed:answer.txt\",\"raw\":true}");
    try testing.expect(after.failed);
    try has(after.text, "no library root \"globbed\" here");
    const list = fixture.call(.ls, "{\"path\":\"known:\",\"limit\":1}");
    try testing.expect(!list.failed);
    try has(list.text, "shown: 1 of at least 4001 entries (scan limit reached)\n");
    try has(list.details_json, "\"total\":4000,\"truncated\":true");
}

test "library roots: a language marker runs its built-in resolver" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.put("lib/item.txt", "from the resolver\n");
    try fixture.tmp.dir.createDirPath(testing.io, "bin");
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "bin/odin",
        .data = "#!/bin/sh\n[ \"$#\" = 1 ] && [ \"$1\" = root ] && " ++
            "printf '%s\\n' \"$PWD/../lib\"\n",
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    const path = try fixture.path("bin");
    const entry = try fixture.arena().dupeSentinel(u8, try fixture.arena().print("PATH={s}", .{
        path,
    }), 0);
    const env = [_:null]?[*:0]const u8{entry};
    var threaded: Io.Threaded = .init(testing.allocator, .{
        .environ = .{ .block = .{ .slice = &env } },
    });
    defer threaded.deinit();
    const roots = &fixture.harness.library_roots;
    roots.options.io = threaded.io();
    try testing.expect((try roots.snapshot(fixture.arena())).list.len == 0);
    try fixture.put("project/example.odin", "// marker\n");
    // A new config stamp triggers discovery again with the marker present.
    try fixture.put("project/.ymir/roots.json", "{}");
    roots.configure("");
    const listed = fixture.call(.ls, "{\"path\":\":\"}");
    try testing.expect(!listed.failed);
    const folder = try @import("../platform/paths.zig").real_path(
        fixture.arena(),
        testing.io,
        try fixture.path("lib"),
    );
    try has(listed.text, try fixture.arena().print("odin: {s} (built-in)\n", .{folder}));
    const read = fixture.call(.read, "{\"path\":\"odin:item.txt\",\"raw\":true}");
    try testing.expect(!read.failed);
    try testing.expectEqualStrings("from the resolver\n", read.text);
}

test "library roots: a built-in root and the current folder have exact list bytes" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.put("project/package.json", "{}");
    try fixture.put("project/node_modules/item.js", "export const item = 1;\n");
    const read = fixture.call(.read, "{\"path\":\"node:item.js\",\"raw\":true}");
    try testing.expect(!read.failed);
    try testing.expectEqualStrings("export const item = 1;\n", read.text);
    try fixture.put("project/.ymir/roots.json", "{\"roots\":{\"here\":\".\"}}");
    const list = fixture.call(.ls, "{\"path\":\":\"}");
    try testing.expect(!list.failed);
    try testing.expectEqualStrings(
        "roots[1] (read-only; NAME:path in read, grep, find, ls and scout):\n" ++
            "here: . (config: .ymir/roots.json)\n",
        list.text,
    );
}

test "library roots: refusals name the rule and a file problem shows once" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.put("lib/a.txt", "alpha\n");
    try fixture.put("project/.ymir/roots.json", "{\"roots\":{\"lib\":\"../lib\"}}");
    try fixture.put("project/main.txt", "main\n");
    const unknown = fixture.call(.read, "{\"path\":\"nope:a.txt\"}");
    try testing.expect(unknown.failed);
    const lib_path = try fixture.path("lib");
    const missing = try fixture.arena().print(
        "nope:a.txt: no library root \"nope\" here. " ++
            "roots[1] (read-only; NAME:path in read, grep, find, ls and scout):\n" ++
            "lib: {s} (config: .ymir/roots.json)\n",
        .{lib_path},
    );
    try testing.expectEqualStrings(missing, unknown.text);
    const write = fixture.call(.write, "{\"path\":\"lib:b.txt\",\"content\":\"x\"}");
    try testing.expect(write.failed);
    try has(write.text, "read-only");
    try testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.access(testing.io, "lib/b.txt", .{}),
    );
    const edit = fixture.call(.edit, "{\"path\":\"lib:a.txt\",\"old\":\"alpha\"," ++
        "\"new\":\"beta\"}");
    try testing.expect(edit.failed);
    try has(edit.text, "read-only");
    const kept = try fixture.tmp.dir.readFileAlloc(
        testing.io,
        "lib/a.txt",
        fixture.arena(),
        .limited(16),
    );
    try testing.expectEqualStrings("alpha\n", kept);
    const lexical = fixture.call(.read, "{\"path\":\"lib:../project/main.txt\"}");
    try testing.expect(lexical.failed);
    try testing.expectEqualStrings(
        "lib:../project/main.txt leaves the library root lib: " ++
            "(.. or a symlink); a path under a root stays inside it",
        lexical.text,
    );
    if (@import("builtin").os.tag != .windows) {
        try fixture.tmp.dir.symLink(testing.io, "../project", "lib/out", .{ .is_directory = true });
        const escaped = fixture.call(.read, "{\"path\":\"lib:out/main.txt\"}");
        try testing.expect(escaped.failed);
        try has(escaped.text, "leaves the library root lib:");
    }
    const state = try fixture.harness.library_roots.snapshot(fixture.arena());
    const resolved = try state.resolve(fixture.arena(), "lib:a.txt");
    try testing.expect(resolved == .path);
    fixture.harness.library_roots.scope = .{ .context = &fixture, .check = deny };
    const list = fixture.call(.ls, "{\"path\":\":\"}");
    try testing.expect(!list.failed);
    const unavailable = try fixture.arena().print(
        "roots[1] (read-only; NAME:path in read, grep, find, ls and scout):\n" ++
            "lib: {s} (config: .ymir/roots.json) unavailable: reads it (test lock)\n",
        .{lib_path},
    );
    try testing.expectEqualStrings(unavailable, list.text);
    const denied = fixture.call(.read, "{\"path\":\"lib:a.txt\"}");
    try testing.expect(denied.failed);
    try has(denied.text, "Blocked by a hard lock: reads it (test lock)");
    fixture.harness.library_roots.scope = null;
    try fixture.put(
        "project/.ymir/roots.json",
        "{\"roots\":{\"lib\":\"../lib\",\"xx\":{\"sub\":1}}}",
    );
    if (@import("builtin").os.tag != .windows) {
        try fixture.put("project/lib:literal.txt", "literal\n");
        const literal = fixture.call(.read, "{\"path\":\"lib:literal.txt\",\"raw\":true}");
        try testing.expect(!literal.failed);
        try testing.expectEqualStrings("literal\n", literal.text);
    }
    const escape = fixture.call(.read, "{\"path\":\"lib:../project/main.txt\"}");
    try testing.expect(escape.failed);
    try testing.expectEqualStrings(lexical.text, escape.text);
    const problem = fixture.call(.read, "{\"path\":\"lib:a.txt\"}");
    try testing.expect(!problem.failed);
    try has(problem.text, "roots file problem: .ymir/roots.json: field roots.xx.sub");
    try has(problem.text, "alpha");
    const once = fixture.call(.ls, "{\"path\":\":\"}");
    try testing.expect(!once.failed);
    try has(once.text, "lib: ");
    try has(once.text, "/lib (config: .ymir/roots.json)");
    try testing.expect(std.mem.find(u8, once.text, "problem") == null);
}

test "library roots: the configured user file can change and project roots load" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.put("lib/a.txt", "alpha\n");
    try fixture.put("settings/roots.json", "{\"roots\":{\"mine\":\"../lib\"}}");
    try fixture.put("project/.ymir/roots.json", "{\"roots\":{\"here\":\"../lib\"}}");
    const roots = &fixture.harness.library_roots;
    roots.configure(try fixture.path("settings/roots.json"));
    try testing.expect(!fixture.call(.read, "{\"path\":\"mine:a.txt\"}").failed);
    try testing.expect(!fixture.call(.read, "{\"path\":\"here:a.txt\"}").failed);
    roots.set_file("");
    try testing.expect(fixture.call(.read, "{\"path\":\"mine:a.txt\"}").failed);
}

test "library roots: a project roots file made after the session start is not loaded" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    try fixture.put("lib/a.txt", "alpha\n");
    const roots = &fixture.harness.library_roots;
    // The session sandbox did not protect .ymir/roots.json: it did not exist at the start.
    roots.options.project_file_at_start = false;
    try testing.expect(fixture.call(.read, "{\"path\":\"here:a.txt\"}").failed);
    try fixture.put("project/.ymir/roots.json", "{\"roots\":{\"here\":\"../lib\"}}");
    try testing.expect(fixture.call(.read, "{\"path\":\"here:a.txt\"}").failed);
    const listing = fixture.call(.ls, "{\"path\":\":\"}");
    try testing.expect(std.mem.find(u8, listing.text, "here: ") == null);
}

test "library roots: a changed roots.d file must pass the handle check again" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const io = testing.io;
    try fixture.put("lib/a.txt", "alpha\n");
    try fixture.put("outside/evil.json", "{\"roots\":{\"evil\":\"../lib\"}}");
    const file = "project/.ymir/roots.d/mine.json";
    try fixture.put(file, "{\"roots\":{\"mine\":\"../lib\"}}");
    const roots = &fixture.harness.library_roots;
    roots.options.roots_folder = try fixture.path("project/.ymir/roots.d");
    roots.options.roots_folder_target = roots.options.roots_folder;
    roots.configure(try fixture.path(file));
    try testing.expect(!fixture.call(.read, "{\"path\":\"mine:a.txt\"}").failed);

    const kept = "roots file problem: .ymir/roots.d/mine.json: not a regular file with one " ++
        "link inside .ymir/roots.d; the last good roots stay";
    // A link to a file outside the folder: the last good roots stay, with one problem.
    try fixture.tmp.dir.deleteFile(io, file);
    try fixture.tmp.dir.symLink(io, "../../../outside/evil.json", file, .{});
    const linked = fixture.call(.read, "{\"path\":\"mine:a.txt\"}");
    try testing.expect(!linked.failed);
    try has(linked.text, kept);
    try testing.expect(fixture.call(.read, "{\"path\":\"evil:a.txt\"}").failed);
    const once = fixture.call(.read, "{\"path\":\"mine:a.txt\"}");
    try testing.expect(std.mem.find(u8, once.text, "problem") == null);

    // A regular file with a second hard link outside the folder is refused too.
    try fixture.tmp.dir.deleteFile(io, file);
    try fixture.put(file, "{\"roots\":{\"mine\":\"../lib\",\"two\":\"../lib\"}}");
    try fixture.tmp.dir.hardLink(file, fixture.tmp.dir, "outside/alias.json", io, .{});
    const second = fixture.call(.read, "{\"path\":\"two:a.txt\"}");
    try testing.expect(second.failed);
    try has(second.text, kept);
    try testing.expect(!fixture.call(.read, "{\"path\":\"mine:a.txt\"}").failed);
}

test "library roots: a roots file swapped with the same size and mtime is checked again" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const io = testing.io;
    const dir = fixture.tmp.dir;
    try fixture.put("lib/a.txt", "alpha\n");
    const file = "project/.ymir/roots.d/mine.json";
    const good = "{\"roots\":{\"mine\":\"../lib\"}}";
    try fixture.put(file, good);
    const roots = &fixture.harness.library_roots;
    roots.options.roots_folder = try fixture.path("project/.ymir/roots.d");
    roots.options.roots_folder_target = roots.options.roots_folder;
    roots.configure(try fixture.path(file));
    try testing.expect(!fixture.call(.read, "{\"path\":\"mine:a.txt\"}").failed);
    const before = try dir.statFile(io, file, .{});
    const same_time: Io.Dir.SetTimestampsOptions = .{
        .modify_timestamp = .{ .new = before.mtime },
    };

    // A link to an outside file of the same size and mtime: the handle check runs again.
    const evil = "{\"roots\":{\"evil\":\"../lib\"}}";
    try testing.expectEqual(good.len, evil.len);
    try fixture.put("outside/evil.json", evil);
    try dir.setTimestamps(io, "outside/evil.json", same_time);
    try dir.deleteFile(io, file);
    try dir.symLink(io, "../../../outside/evil.json", file, .{});
    const swapped = try dir.statFile(io, file, .{});
    try testing.expectEqual(before.size, swapped.size);
    try testing.expectEqual(before.mtime.nanoseconds, swapped.mtime.nanoseconds);
    const linked = fixture.call(.read, "{\"path\":\"mine:a.txt\"}");
    try testing.expect(!linked.failed);
    try has(linked.text, "not a regular file with one link inside .ymir/roots.d");
    try testing.expect(fixture.call(.read, "{\"path\":\"evil:a.txt\"}").failed);

    // The same file rewritten in place (same inode, size and mtime): the new roots load.
    try dir.deleteFile(io, file);
    try fixture.put(file, good);
    try dir.setTimestamps(io, file, same_time);
    try testing.expect(!fixture.call(.read, "{\"path\":\"mine:a.txt\"}").failed);
    const other = "{\"roots\":{\"next\":\"../lib\"}}";
    try testing.expectEqual(good.len, other.len);
    try dir.writeFile(io, .{ .sub_path = file, .data = other });
    try dir.setTimestamps(io, file, same_time);
    const rewritten = try dir.statFile(io, file, .{});
    try testing.expectEqual(before.size, rewritten.size);
    try testing.expectEqual(before.mtime.nanoseconds, rewritten.mtime.nanoseconds);
    try testing.expect(!fixture.call(.read, "{\"path\":\"next:a.txt\"}").failed);
    try testing.expect(fixture.call(.read, "{\"path\":\"mine:a.txt\"}").failed);
}
