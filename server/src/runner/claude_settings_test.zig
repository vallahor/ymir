//! Tests of the Claude Code backend's settings lever and sandbox profile.

const std = @import("std");
const testing = std.testing;
const claude_settings = @import("claude_settings.zig");
const policy_layers = @import("../policy/layers.zig");
const Policy = policy_layers.Policy;
const Profile = @import("../sandbox/profile.zig");

const ROOTS: policy_layers.Roots = .{
    .home = "/h",
    .project = "/p",
    .workspace = "/p",
    .tmp = "/t",
};

/// The settings of a policy with `global` and `session` layer texts.
fn settings_of(global: ?[]const u8, session: ?[]const u8) !claude_settings.Settings {
    var policy = try Policy.load(testing.allocator, &.{ global, null, null, session }, ROOTS);
    defer policy.deinit();
    return claude_settings.build(testing.allocator, &policy, .inherit);
}

/// True when the settings' `list` ("deny" or "ask") holds `entry`.
fn has(settings: claude_settings.Settings, list: []const u8, entry: []const u8) !bool {
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        settings.text,
        .{},
    );
    defer parsed.deinit();
    const items = parsed.value.object.get("permissions").?.object.get(list).?.array.items;
    for (items) |item| {
        if (std.mem.eql(u8, item.string, entry)) return true;
    }
    return false;
}

test "claude settings: floor: the secrets, ymir's state and sudo are denied with no rule" {
    var settings = try settings_of(null, null);
    defer settings.deinit(testing.allocator);
    try testing.expect(try has(settings, "deny", "Read(//h/.ssh/**)") and try has(
        settings,
        "deny",
        "Edit(//h/.ymir/**)",
    ) and try has(settings, "deny", "Bash(sudo:*)"));
}

test "claude settings: deny rule: an exec deny with a final star is a Bash prefix entry" {
    var settings = try settings_of("{\"rules\":[{\"deny\":\"exec git push *\"}]}", null);
    defer settings.deinit(testing.allocator);
    try testing.expect(try has(settings, "deny", "Bash(git push:*)"));
}

test "claude settings: ask rule: an ask entry disables the bypass mode" {
    var settings = try settings_of(null, "{\"rules\":[{\"ask\":\"file.read /p/secret/**\"}]}");
    defer settings.deinit(testing.allocator);
    try testing.expect(try has(settings, "ask", "Read(//p/secret/**)") and settings.bypass_off and
        std.mem.find(u8, settings.text, "\"disableBypassPermissionsMode\":\"disable\"") != null);
}

test "claude settings: no ask: the bypass mode stays" {
    var settings = try settings_of("{\"rules\":[{\"deny\":\"exec git push *\"}]}", null);
    defer settings.deinit(testing.allocator);
    try testing.expect(!settings.bypass_off and
        std.mem.find(u8, settings.text, "disableBypassPermissionsMode") == null);
}

test "claude settings: overridden: a global deny that a session allow can undo is left to the check" {
    var settings = try settings_of(
        "{\"rules\":[{\"deny\":\"exec curl *\"}]}",
        "{\"rules\":[{\"allow\":\"exec curl example.com\"}]}",
    );
    defer settings.deinit(testing.allocator);
    try testing.expect(!try has(settings, "deny", "Bash(curl:*)"));
}

/// The `list` ("deny" or "ask") of the settings, joined with "\n"; "" when the key is absent.
fn list_of(arena: std.mem.Allocator, settings: claude_settings.Settings, list: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, settings.text, .{});
    const value = parsed.object.get("permissions").?.object.get(list) orelse return "";
    var items: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |item| try items.append(arena, item.string);
    return std.mem.join(arena, "\n", items.items);
}

fn listed(list: []const u8, entry: []const u8) bool {
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, entry)) return true;
    }
    return false;
}

test "claude settings: a mixed policy: each deny and ask, the floor, a local allow, no ask" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rules = "{\"rules\":[{\"deny\":\"exec git push *\"}," ++
        "{\"deny\":\"exec npm|pnpm publish\"}," ++
        "{\"deny\":\"exec make *.o\"},{\"deny\":\"exec *\"},{\"deny\":\"file.write secret/**\"}," ++
        "{\"deny\":\"file.read ~/.aws2/**\"},{\"deny\":\"file.read src/[ab].key\"}," ++
        "{\"deny\":\"mcp srv/tool\"},{\"ask\":\"exec curl *\"},{\"ask\":\"file.write docs/**\"}," ++
        "{\"allow\":\"exec git status\"}]}";
    var mixed = try settings_of(rules, null);
    defer mixed.deinit(testing.allocator);
    const deny = try list_of(arena, mixed, "deny");
    // A prefix, one entry per alternative, every command, real paths, `~/` under the home; the
    // floor: the secrets, ymir's state and each session's settings file.
    for ([_][]const u8{
        "Bash(git push:*)",
        "Bash(npm publish)",
        "Bash(pnpm publish)",
        "Bash",
        "Edit(//p/secret/**)",
        "Read(//h/.aws2/**)",
        "Read(//h/.ssh/**)",
        "Edit(//h/.ymir/**)",
        "Edit(//p/.ymir/local/sessions/*/settings.json)",
    }) |entry| try testing.expect(listed(deny, entry));
    // Not Claude's syntax: a glob inside a word, a class, mcp; an allow is never written.
    for ([_][]const u8{ "make", "[ab]", "srv", "status" }) |word| {
        try testing.expect(std.mem.find(u8, deny, word) == null);
    }
    const ask = try list_of(arena, mixed, "ask");
    try testing.expectEqualStrings("Bash(curl:*)\nEdit(//p/docs/**)", ask);
    try testing.expect(mixed.bypass_off);
    // A more local allow may undo part of a deny: those denies and the asks of its kinds are
    // left to the check.
    var local = try settings_of(
        rules,
        "{\"rules\":[{\"allow\":\"exec git push origin *\"},{\"allow\":\"file.write docs/a.md\"}]}",
    );
    defer local.deinit(testing.allocator);
    const local_deny = try list_of(arena, local, "deny");
    try testing.expect(!listed(local_deny, "Bash(git push:*)"));
    try testing.expect(!listed(local_deny, "Bash"));
    try testing.expect(listed(local_deny, "Read(//h/.aws2/**)"));
    try testing.expectEqualStrings("", try list_of(arena, local, "ask"));
    // No ask rule: the bypass stays and the ask list is empty.
    var plain = try settings_of("{\"rules\":[{\"deny\":\"exec rm *\"}]}", null);
    defer plain.deinit(testing.allocator);
    try testing.expect(!plain.bypass_off);
    try testing.expectEqualStrings("", try list_of(arena, plain, "ask"));
    try testing.expect(listed(try list_of(arena, plain, "deny"), "Bash(rm:*)"));
}

/// The settings text of an empty policy with `attribution`.
fn attribution_text(attribution: claude_settings.Attribution) !claude_settings.Settings {
    var policy = try Policy.load(testing.allocator, &.{ null, null, null, null }, ROOTS);
    defer policy.deinit();
    return claude_settings.build(testing.allocator, &policy, attribution);
}

test "claude settings: attribution inherit: the file has no attribution keys" {
    var settings = try attribution_text(.inherit);
    defer settings.deinit(testing.allocator);
    try testing.expect(std.mem.find(u8, settings.text, "attribution") == null);
    try testing.expect(std.mem.find(u8, settings.text, "includeCoAuthoredBy") == null);
}

test "claude settings: attribution off: empty commit and pr texts, no co-author line" {
    var settings = try attribution_text(.off);
    defer settings.deinit(testing.allocator);
    const parsed =
        try std.json.parseFromSlice(std.json.Value, testing.allocator, settings.text, .{});
    defer parsed.deinit();
    const attribution = parsed.value.object.get("attribution").?.object;
    try testing.expectEqual(2, attribution.count());
    try testing.expectEqualStrings("", attribution.get("commit").?.string);
    try testing.expectEqualStrings("", attribution.get("pr").?.string);
    try testing.expectEqual(false, parsed.value.object.get("includeCoAuthoredBy").?.bool);
    // The permissions stay.
    try testing.expect(try has(settings, "deny", "Bash(sudo:*)"));
}

test "claude settings: attribution on: Claude's default stays, the file has no attribution keys" {
    var settings = try attribution_text(.on);
    defer settings.deinit(testing.allocator);
    var inherit = try attribution_text(.inherit);
    defer inherit.deinit(testing.allocator);
    try testing.expectEqualStrings(inherit.text, settings.text);
    try testing.expect(std.mem.find(u8, settings.text, "includeCoAuthoredBy") == null);
}

test "claude settings: bash entries: alternatives give one entry each, a glob word gives none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var alternatives: std.ArrayList([]const u8) = .empty;
    try claude_settings.bash_entries(arena, "git push|pull *", &alternatives);
    var globbed: std.ArrayList([]const u8) = .empty;
    try claude_settings.bash_entries(arena, "rm* *", &globbed);
    const joined = try std.mem.join(arena, " ", alternatives.items);
    try testing.expect(std.mem.eql(u8, "Bash(git push:*) Bash(git pull:*)", joined) and
        globbed.items.len == 0);
}

test "claude settings: bash limit: an exec rule with 16 Bash entries is written" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var entries: std.ArrayList([]const u8) = .empty;
    try claude_settings.bash_entries(
        arena_state.allocator(),
        "a|b|c|d|e|f|g|h|i|j|k|l|m|n|o|p *",
        &entries,
    );
    try testing.expectEqual(@as(usize, 16), entries.items.len);
}

test "claude settings: bash limit: an exec rule past 16 Bash entries is left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var entries: std.ArrayList([]const u8) = .empty;
    try claude_settings.bash_entries(
        arena_state.allocator(),
        "a|b|c|d|e|f|g|h|i|j|k|l|m|n|o|p|q *",
        &entries,
    );
    try testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "claude settings: rule forms: Read(//<abs glob>), Edit(//<abs glob>) and Bash(<cmd>)" {
    var settings = try settings_of("{\"rules\":[{\"deny\":\"file.read /p/secret/**\"}," ++
        "{\"deny\":\"file.write /p/gen/**\"},{\"deny\":\"exec make clean\"}]}", null);
    defer settings.deinit(testing.allocator);
    try testing.expect(try has(settings, "deny", "Read(//p/secret/**)") and try has(
        settings,
        "deny",
        "Edit(//p/gen/**)",
    ) and try has(settings, "deny", "Bash(make clean)"));
}

test "claude settings: left out: a path glob with a class or braces" {
    var settings = try settings_of(
        "{\"rules\":[{\"deny\":\"file.read /p/[ab]/**\"},{\"deny\":\"file.read /p/{a,b}/**\"}]}",
        null,
    );
    defer settings.deinit(testing.allocator);
    try testing.expect(!try has(settings, "deny", "Read(//p/[ab]/**)") and
        !try has(settings, "deny", "Read(//p/{a,b}/**)"));
}

/// The profile of Claude's own trees with `config_dir` ($CLAUDE_CONFIG_DIR, "" for none).
fn own_profile(arena: std.mem.Allocator, config_dir: []const u8) !Profile {
    const own = try claude_settings.own_trees(arena, "/h", config_dir);
    return claude_settings.sandbox_profile(arena, .{ .write_roots = &.{"/p"} }, own);
}

test "claude settings: own trees: $CLAUDE_CONFIG_DIR is writable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const profile = try own_profile(arena_state.allocator(), "/c/claude");
    try testing.expect(profile.writable("/c/claude/settings.json"));
}

test "claude settings: own trees: $CLAUDE_CONFIG_DIR replaces ~/.claude and ~/.claude.json" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const profile = try own_profile(arena_state.allocator(), "/c/claude");
    try testing.expect(!profile.writable("/h/.claude/settings.json") and
        !profile.writable("/h/.claude.json"));
}

test "claude settings: own trees: Claude's data, state and cache folders are always writable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const profile = try own_profile(arena_state.allocator(), "/c/claude");
    try testing.expect(profile.writable("/h/.local/share/claude/a") and
        profile.writable("/h/.local/state/claude/a") and profile.writable("/h/.cache/claude/a"));
}

test "claude settings: sandbox text: Claude's own tree is writable and its credentials not hidden" {
    const builtin = @import("builtin");
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const seatbelt = @import("../sandbox/seatbelt.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "h/.claude");
    try tmp.dir.createDirPath(testing.io, "h/.ssh");
    try tmp.dir.createDirPath(testing.io, "p");
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "h" });
    const credentials = try std.fs.path.join(arena, &.{ home, ".claude/.credentials.json" });
    const base = try Profile.build(arena, testing.io, .{
        .write = &.{try std.fs.path.join(arena, &.{ root, "p" })},
        .home = home,
        .hide = &.{
            .{ .path = try std.fs.path.join(arena, &.{ home, ".ssh" }), .tree = true },
            .{ .path = credentials, .tree = false },
        },
    });
    const own_tree = try std.fs.path.join(arena, &.{ home, ".claude" });
    const own = try claude_settings.own_trees(arena, home, "");
    const profile = try claude_settings.sandbox_profile(arena, base, own);
    var text: std.Io.Writer.Allocating = .init(arena);
    try seatbelt.write_profile(&text.writer, &profile);
    const sbpl = text.written();
    const contains = struct {
        fn in(haystack: []const u8, part: []const u8) bool {
            return std.mem.find(u8, haystack, part) != null;
        }
    }.in;
    try testing.expect(contains(sbpl, try arena.print("(subpath \"{s}\")", .{own_tree})));
    try testing.expect(contains(sbpl, "(regex #\"^"));
    try testing.expect(contains(sbpl, "/.ssh"));
    try testing.expect(!contains(sbpl, "deny network-outbound (remote ip"));
    try testing.expect(!contains(sbpl, credentials));
    // Without its own trees the floor hides the credentials.
    var plain_text: std.Io.Writer.Allocating = .init(arena);
    try seatbelt.write_profile(&plain_text.writer, &base);
    try testing.expect(contains(plain_text.written(), credentials));
    // The child's argv starts under sandbox-exec with this profile; the command comes last.
    const argv = try seatbelt.wrap(arena, &profile, &.{ "/usr/local/bin/claude", "-p" }, "");
    try testing.expect(argv.len > 3);
    try testing.expectEqualStrings(seatbelt.SANDBOX_EXEC, argv[0]);
    try testing.expectEqualStrings("-p", argv[1]);
    try testing.expectEqualStrings(sbpl, argv[2]);
    try testing.expectEqualStrings("/usr/local/bin/claude", argv[argv.len - 2]);
    try testing.expectEqualStrings("-p", argv[argv.len - 1]);
}

test "claude settings: sandbox text: the child's whole profile is the reference text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const seatbelt = @import("../sandbox/seatbelt.zig");
    const own = try claude_settings.own_trees(arena, "/h", "");
    // The floor's hidden paths: the credentials file inside ~/.claude and an atomic-write
    // sibling of ~/.claude.json are Claude's own; ~/.ssh stays hidden.
    const base: Profile = .{ .write_roots = &.{"/p"}, .hide = &.{
        .{ .path = "/h/.ssh", .tree = true },
        .{ .path = "/h/.claude/.credentials.json", .tree = false },
        .{ .path = "/h/.claude.json.backup", .tree = false },
    } };
    const profile = try claude_settings.sandbox_profile(arena, base, own);
    var text: std.Io.Writer.Allocating = .init(arena);
    try seatbelt.write_profile(&text.writer, &profile);
    // The text that the reference's sandbox_sbpl gives for the same trees and secrets, plus the
    // socket connect denial of the hidden tree (seatbelt checks a connect as network-outbound).
    try testing.expectEqualStrings("(version 1)\n(allow default)\n(deny file-write*)\n" ++
        "(allow file-write* (subpath \"/dev\") (subpath \"/p\")" ++
        " (subpath \"/h/.claude\") (regex #\"^/h/\\.claude\\.[^/]*$\")" ++
        " (subpath \"/h/.claude.json\") (regex #\"^/h/\\.claude\\.json\\.[^/]*$\")" ++
        " (subpath \"/h/.local/share/claude\")" ++
        " (regex #\"^/h/\\.local/share/claude\\.[^/]*$\")" ++
        " (subpath \"/h/.local/state/claude\")" ++
        " (regex #\"^/h/\\.local/state/claude\\.[^/]*$\")" ++
        " (subpath \"/h/.cache/claude\") (regex #\"^/h/\\.cache/claude\\.[^/]*$\"))\n" ++
        "(deny file-read* file-write* (subpath \"/h/.ssh\"))\n" ++
        "(deny network-outbound (subpath \"/h/.ssh\"))\n", text.written());
}

test "claude settings: sandbox profile: the network is on and Claude's own trees are writable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const own = try claude_settings.own_trees(arena_state.allocator(), "/h", "");
    const base: Profile = .{ .write_roots = &.{"/p"} };
    const profile = try claude_settings.sandbox_profile(arena_state.allocator(), base, own);
    try testing.expect(profile.net.effective() == .on and profile.writable(
        "/h/.claude/settings.json",
    ) and profile.writable("/h/.claude.json") and profile.writable("/p/a") and
        !profile.writable("/h/b"));
}
