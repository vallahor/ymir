//! Stream rules: a markdown file with a regex in its frontmatter. While an answer streams, the
//! end of its text or of a tool call's arguments is matched; at the first match the stream is
//! cut, the partial answer goes, and the request goes again with the rule's body as a
//! reminder. A rule costs nothing until it is needed (it is not in the system prompt). Each
//! rule fires once per run.
//!
//!   ---
//!   name: no-unwrap
//!   ttsr: \.unwrap\(\)
//!   scope: tool        (text, tool or any; default any)
//!   ---
//!   Never call unwrap() in this codebase: return the error with ?.
//!
//! The folders are the user's `~/.ymir/rules`, the project's `.ymir/rules` and one more folder
//! from `YMIR_RULES_DIR`, in this order; each `*.md` file in them is a rule.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pike = @import("../regex/pike.zig");
const skills = @import("../runner/skills.zig");

pub const RULES_MAX = 64;
/// The bytes of the end of the text that a rule is matched against.
pub const WINDOW_BYTES = 4000;
/// A larger rule file is not read.
pub const FILE_BYTES_MAX = 1 << 20;
/// The memory budget of one match (capture copies of the Pike VM). A match over it is no match.
const RUN_BYTES_MAX = 8 << 20;
/// The folders a load reads.
pub const DIRS_MAX = 3;

pub const Scope = enum { any, text, tool };

/// A rule as its file gives it. The texts and the program are in the parse's arena.
pub const Rule = struct {
    name: []const u8,
    body: []const u8,
    scope: Scope,
    program: pike.Program,
};

/// A rule file's text: its rule, or null without a `ttsr` pattern that compiles. `file_name`
/// (without `.md`) is the name when the frontmatter has none.
pub fn parse(arena: Allocator, text: []const u8, file_name: []const u8) Allocator.Error!?Rule {
    var pattern = try skills.field(arena, text, "ttsr");
    if (pattern.len == 0) return null;
    if (pattern.len >= 2 and (pattern[0] == '"' or pattern[0] == '\'') and
        pattern[pattern.len - 1] == pattern[0]) pattern = pattern[1 .. pattern.len - 1];
    // Byte mode, no Unicode decoding: a pattern matches the bytes of the stream.
    const program = pike.create(arena, pattern, .{ .unicode = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadRegex, error.ProgramTooBig => return null,
    };
    var name = try skills.field(arena, text, "name");
    if (name.len == 0) name = file_name;
    var body = skills.body(text);
    if (body.len == 0) body = try arena.print(
        "Rule {s}: the output matched {s}.",
        .{ name, pattern },
    );
    const scope = scope_of(try skills.field(arena, text, "scope"));
    return .{ .name = name, .body = body, .scope = scope, .program = program };
}

fn scope_of(text: []const u8) Scope {
    var lower: [8]u8 = undefined;
    if (text.len > lower.len) return .any;
    const name = lower[0..text.len];
    std.ascii.lowerString(name, text);
    return std.meta.stringToEnum(Scope, name) orelse .any;
}

/// The rule text the next request carries.
pub fn reminder(arena: Allocator, rule: *const Rule) Allocator.Error![]const u8 {
    return arena.print(
        "<system-reminder>Rule {s} (your answer was stopped and is asked again):\n{s}" ++
            "</system-reminder>",
        .{ rule.name, rule.body },
    );
}

/// The app's line when a rule cut an answer.
pub fn note(arena: Allocator, rule: *const Rule) Allocator.Error![]const u8 {
    return arena.print("Rule {s} stopped the answer: asked again with it", .{
        rule.name,
    });
}

/// The rules of an agent: read once, at its first run; the fired ones are per run.
pub const Set = struct {
    arena: std.heap.ArenaAllocator,
    rules: std.ArrayList(Rule) = .empty,
    /// A VM per rule, reused by each match (gpa).
    machines: std.ArrayList(pike.Machine) = .empty,
    /// Per rule, the first rule of its name: rules of one name fire once together.
    groups: [RULES_MAX]u8 = undefined,
    fired: std.bit_set.Integer(RULES_MAX) = .empty,
    loaded: bool = false,

    pub fn init(gpa: Allocator) Set {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(set: *Set, gpa: Allocator) void {
        for (set.machines.items) |*machine| machine.deinit(gpa);
        set.machines.deinit(gpa);
        set.arena.deinit();
        set.* = undefined;
    }

    pub fn count(set: *const Set) usize {
        return set.rules.items.len;
    }

    /// Reads the `*.md` files of `dirs` once per set, up to `RULES_MAX` rules. A folder or a
    /// file that cannot be read and a file without a rule are left out. The files of a folder
    /// come in the order the folder lists them, not sorted: the reference reads them the same
    /// way.
    pub fn load(
        set: *Set,
        gpa: Allocator,
        io: std.Io,
        dirs: []const []const u8,
    ) Allocator.Error!void {
        if (set.loaded) return;
        set.loaded = true;
        assert(dirs.len <= DIRS_MAX);
        const arena = set.arena.allocator();
        for (dirs) |path| {
            var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var entries = dir.iterate();
            while (entries.next(io) catch null) |entry| {
                if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
                if (set.rules.items.len == RULES_MAX) continue;
                const limit: std.Io.Limit = .limited(FILE_BYTES_MAX);
                const read = dir.readFileAlloc(io, entry.name, arena, limit);
                const text = read catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                const file_name = try arena.dupe(u8, entry.name[0 .. entry.name.len - 3]);
                const rule = try parse(arena, text, file_name) orelse continue;
                try set.add(gpa, rule);
            }
        }
    }

    pub fn add(set: *Set, gpa: Allocator, rule: Rule) Allocator.Error!void {
        assert(set.rules.items.len < RULES_MAX);
        const index: u8 = @intCast(set.rules.items.len);
        var group = index;
        for (set.rules.items, 0..) |earlier, earlier_index| {
            if (std.mem.eql(u8, earlier.name, rule.name)) {
                group = @intCast(earlier_index);
                break;
            }
        }
        try set.machines.ensureUnusedCapacity(gpa, 1);
        try set.rules.append(set.arena.allocator(), rule);
        const last = &set.rules.items[set.rules.items.len - 1];
        set.machines.appendAssumeCapacity(try .init(gpa, &last.program, RUN_BYTES_MAX));
        set.groups[index] = group;
    }

    /// A new run: every rule can fire again.
    pub fn run_start(set: *Set) void {
        set.fired = .empty;
    }

    /// The first rule not fired in this run that the end of `text` (an answer's text so far,
    /// or a tool call's arguments) breaks.
    pub fn hit(set: *Set, gpa: Allocator, text: []const u8, tool: bool) Allocator.Error!?u8 {
        const tail = text[text.len -| WINDOW_BYTES..];
        if (set.rules.items.len == 0 or tail.len == 0) return null;
        for (set.rules.items, set.machines.items, 0..) |*rule, *machine, index| {
            switch (rule.scope) {
                .any => {},
                .text => if (tool) continue,
                .tool => if (!tool) continue,
            }
            if (set.fired.isSet(set.groups[index])) continue;
            const program = &rule.program;
            const run = pike.run(gpa, machine, program, tail, 0, false);
            const result = run catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Over => continue,
            };
            if (result.matched) return @intCast(index);
        }
        return null;
    }

    /// Rule `index` broke the stream: it and the rules of its name are fired for this run.
    pub fn fire(set: *Set, index: u8) void {
        assert(index < set.rules.items.len);
        set.fired.set(set.groups[index]);
    }
};

const testing = std.testing;

test "stream rules: a file gives its name, pattern, scope and body; a bad pattern gives none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = (try parse(
        arena,
        "---\nname: no-unwrap\nttsr: \\.unwrap\\(\\)\nscope: Tool\n---\nUse ? instead.",
        "unwrap",
    )).?;
    try testing.expectEqualStrings("no-unwrap", full.name);
    try testing.expectEqualStrings("Use ? instead.", full.body);
    try testing.expectEqual(Scope.tool, full.scope);
    // The file name is the name; an empty body says the pattern; quotes around it go.
    const bare = (try parse(arena, "---\nttsr: '^bad$'\nscope: other\n---\n", "fixture")).?;
    try testing.expectEqualStrings("fixture", bare.name);
    try testing.expectEqualStrings("Rule fixture: the output matched ^bad$.", bare.body);
    try testing.expectEqual(Scope.any, bare.scope);
    try testing.expectEqual(null, try parse(arena, "---\nttsr: '(foo'\n---\nx", "bad"));
    try testing.expectEqual(null, try parse(arena, "---\nname: x\n---\nno pattern", "x"));
    try testing.expectEqual(null, try parse(arena, "ttsr: x\n", "x"));
    const reminder_text = try reminder(arena, &full);
    try testing.expectEqualStrings("<system-reminder>Rule no-unwrap (your answer was " ++
        "stopped and is asked again):\nUse ? instead.</system-reminder>", reminder_text);
    try testing.expectEqualStrings(
        "Rule no-unwrap stopped the answer: asked again with it",
        try note(arena, &full),
    );
}

test "stream rules: a match takes the scope, the window and the fired rules of a run" {
    const gpa = testing.allocator;
    var set: Set = .init(gpa);
    defer set.deinit(gpa);
    const arena = set.arena.allocator();
    const texts = [_][]const u8{
        "---\nname: danger\nttsr: danger|dandan\nscope: tool\n---\nStop.",
        "---\nname: words\nttsr: \\bbad\\b\nscope: text\n---\nNo.",
        "---\nname: danger\nttsr: risk\n---\nStop.",
    };
    for (texts) |text| try set.add(gpa, (try parse(arena, text, "file")).?);
    try testing.expectEqual(null, try set.hit(gpa, "", true));
    try testing.expectEqual(null, try set.hit(gpa, "danger", false));
    try testing.expectEqual(@as(?u8, 0), try set.hit(gpa, "{\"a\":\"danger\"}", true));
    try testing.expectEqual(null, try set.hit(gpa, "badge", false));
    try testing.expectEqual(@as(?u8, 1), try set.hit(gpa, "a bad one", false));
    try testing.expectEqual(null, try set.hit(gpa, "a bad one", true));
    // Only the end of the text counts.
    const filler: [WINDOW_BYTES]u8 = @splat('x');
    const long = try std.mem.concat(arena, u8, &.{ "danger", &filler });
    try testing.expectEqual(null, try set.hit(gpa, long, true));
    const at_edge = try std.mem.concat(arena, u8, &.{ "danger", filler[6..] });
    try testing.expectEqual(@as(?u8, 0), try set.hit(gpa, at_edge, true));
    // A fired rule and the rules of its name rest until the next run.
    set.fire(0);
    try testing.expectEqual(null, try set.hit(gpa, "danger risk", true));
    try testing.expectEqual(@as(?u8, 1), try set.hit(gpa, "bad", false));
    set.run_start();
    try testing.expectEqual(@as(?u8, 2), try set.hit(gpa, "risk", false));
}

test "stream rules: a load reads the md files of each folder once, up to the limit" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "user");
    try tmp.dir.createDirPath(io, "project/sub.md");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/one.md", .data = "---\nttsr: one\n---\nOne." });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/two.txt", .data = "---\nttsr: two\n---\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/bad.md", .data = "---\nttsr: (x\n---\n" });
    const three = "---\nttsr: three\n---\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "project/three.md", .data = three });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dirs = [_][]const u8{
        try std.fs.path.join(arena, &.{ base, "user" }),
        try std.fs.path.join(arena, &.{ base, "project" }),
        try std.fs.path.join(arena, &.{ base, "missing" }),
    };
    var set: Set = .init(gpa);
    defer set.deinit(gpa);
    try set.load(gpa, io, &dirs);
    try testing.expectEqual(2, set.count());
    try testing.expectEqualStrings("one", set.rules.items[0].name);
    try testing.expectEqualStrings("three", set.rules.items[1].name);
    const three_body = set.rules.items[1].body;
    try testing.expectEqualStrings("Rule three: the output matched three.", three_body);
    // Loaded once: a later file waits for the next agent.
    try tmp.dir.writeFile(io, .{ .sub_path = "user/four.md", .data = "---\nttsr: four\n---\n" });
    try set.load(gpa, io, &dirs);
    try testing.expectEqual(2, set.count());
}

test "stream rules: the rules of a folder keep the folder's listing order, not sorted" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const names = [_][]const u8{ "m", "b", "z", "a", "q", "c", "y", "d" };
    for (names) |name| {
        var path_buffer: [16]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}.md", .{name});
        var text_buffer: [32]u8 = undefined;
        const text = try std.mem.print(&text_buffer, "---\nttsr: {s}\n---\n", .{name});
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The order the folder lists its files in.
    var listed: std.ArrayList([]const u8) = .empty;
    {
        var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        for (0..names.len + 1) |_| {
            const entry = try entries.next(io) orelse break;
            try listed.append(arena, try arena.dupe(u8, entry.name[0 .. entry.name.len - 3]));
        }
    }
    try testing.expectEqual(names.len, listed.items.len);
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var set: Set = .init(gpa);
    defer set.deinit(gpa);
    try set.load(gpa, io, &.{base});
    try testing.expectEqual(names.len, set.count());
    for (listed.items, set.rules.items) |name, rule| {
        try testing.expectEqualStrings(name, rule.name);
    }
}
