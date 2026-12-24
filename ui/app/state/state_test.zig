const std = @import("std");
const state_file = @import("state.zig");
const drafts = @import("drafts.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const State = state_file.State;

fn parse_text(text: []const u8) !State {
    return state_file.parse(gpa, text, .{});
}

fn rejected(text: []const u8) bool {
    var s = state_file.parse(gpa, text, .{}) catch |err| return err == error.NotState;
    s.deinit(gpa);
    return false;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

/// Any file other than the two expected state files is a leftover, regardless of its name.
fn tmp_files(dir: std.Io.Dir) !u32 {
    var it = dir.iterate();
    for (0..3) |_| {
        const entry = try it.next(io) orelse return 0;
        if (!std.mem.eql(u8, entry.name, "state.json") and
            !std.mem.eql(u8, entry.name, "state.json.bad")) return 1;
    }
    return 1;
}

fn exists(dir: std.Io.Dir, path: []const u8) bool {
    dir.access(io, path, .{}) catch return false;
    return true;
}

fn write_file(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

fn read_file(dir: std.Io.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(io, path, gpa, .limited(state_file.MAX_BYTES * 2));
}

test "state: retired memory settings are ignored and not saved" {
    const fixture_text = @embedFile("../testdata/state_retired_memory_settings.json");
    const fixture = try std.json.parseFromSlice(std.json.Value, gpa, fixture_text, .{});
    defer fixture.deinit();
    const states = fixture.value.object.get("states").?.array.items;
    const retired_keys = fixture.value.object.get("retired_keys").?.array.items;
    try testing.expectEqual(9, states.len);
    try testing.expectEqual(3, retired_keys.len);
    // Removed keys take the normal path of an unknown field, whatever their old type.
    for (states) |input| {
        const raw = try std.json.Stringify.valueAlloc(gpa, input, .{});
        defer gpa.free(raw);
        var s = try parse_text(raw);
        defer s.deinit(gpa);
        try testing.expectEqual(120, s.settings.ui_scale);
        try testing.expectEqualStrings("Keep this title", s.session_names.get("legacy").?);
        const data = try state_file.marshal(gpa, &s);
        defer gpa.free(data);
        const saved = try std.json.parseFromSlice(std.json.Value, gpa, data, .{});
        defer saved.deinit();
        try testing.expect(saved.value == .object);
        const root = saved.value.object;
        const settings = root.get("settings").?.object;
        for (retired_keys) |key| {
            try testing.expect(!root.contains(key.string));
            try testing.expect(!settings.contains(key.string));
        }
    }
}

// last_visited (saved) keeps the most recent visits.
test "state: last_visited is bounded" {
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    var buffer: [32]u8 = undefined;
    for (0..state_file.LAST_VISITED_KEEP + 1) |i| {
        try state_file.mark_visited(
            gpa,
            &s,
            try std.mem.print(&buffer, "/s/{d}.jsonl", .{i}),
            @intCast(i),
        );
    }
    try testing.expectEqual(state_file.LAST_VISITED_KEEP * 4 / 5, s.last_visited.count());
    try testing.expect(!s.last_visited.contains("/s/0.jsonl"));
    try testing.expect(
        s.last_visited.contains(
            try std.mem.print(&buffer, "/s/{d}.jsonl", .{state_file.LAST_VISITED_KEEP}),
        ),
    );
}

test "state: a round trip keeps pins, visits and layout" {
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    _ = try state_file.toggle_pin(gpa, &s.pinned_projects, "/p/a");
    _ = try state_file.toggle_pin(gpa, &s.pinned_sessions, "/s/1.jsonl");
    _ = try state_file.toggle_pin(gpa, &s.pinned_sessions, "/s/ção 😀.jsonl");
    try state_file.mark_visited(gpa, &s, "/s/1.jsonl", 1700000000);
    s.layout = .{
        .sidebar_w = 300.5,
        .right_w = 420,
        .chat_width = .wide,
        .sidebar_hidden = true,
        .right_hidden = true,
        .rail_hidden = true,
    };
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    try testing.expect(data.len > 0);
    var got = try parse_text(data);
    defer got.deinit(gpa);
    try testing.expectEqual(1, got.pinned_projects.items.len);
    try testing.expectEqualStrings("/p/a", got.pinned_projects.items[0]);
    try testing.expectEqual(2, got.pinned_sessions.items.len);
    try testing.expectEqualStrings("/s/ção 😀.jsonl", got.pinned_sessions.items[1]);
    try testing.expectEqual(1700000000, got.last_visited.get("/s/1.jsonl").?);
    try testing.expectEqual(s.layout, got.layout);
    try testing.expect(contains(data, "\"version\": 1"));
}

test "state: map keys with an emoji survive a round trip" {
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try state_file.mark_visited(gpa, &s, "/s/😀 a.jsonl", 7);
    try state_file.set_project_mode(gpa, &s, "/p/🚀", .full);
    // A literal backslash-U in a path stays as it is.
    try state_file.set_project_mode(gpa, &s, "/p/\\U0001f600", .ask);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    try testing.expect(contains(data, "\"/s/😀 a.jsonl\""));
    var got = try parse_text(data);
    defer got.deinit(gpa);
    try testing.expectEqual(7, got.last_visited.get("/s/😀 a.jsonl").?);
    try testing.expectEqual(.full, state_file.project_mode(&got, "/p/🚀").?);
    try testing.expectEqual(.ask, state_file.project_mode(&got, "/p/\\U0001f600").?);
    // \UXXXXXXXX is not a JSON escape: a file that holds one is not a state file.
    try testing.expectError(error.NotState, parse_text(
        \\{"version":1,"last_visited":{"/s/\U0001f600.jsonl":5},"project_modes":{"/p/\U0001f680":"full"}}
    ));
}

test "state: a parse rejects what is not a state file" {
    for ([_][]const u8{
        "",
        "garbage",
        "[]",
        \\{"version":2}
        ,
        "{}",
        \\{"version":1,"pinned_projects":[1]}
        ,
        \\{"version":1,"layout":"x"}
        ,
    }) |bad| {
        errdefer std.debug.print("{s} must be rejected\n", .{bad});
        try testing.expect(rejected(bad));
    }
}

test "state: the ask mode parses, an unknown name keeps the default" {
    var s = try parse_text(
        \\{"version":1,"settings":{"ask":"prefer"}}
    );
    defer s.deinit(gpa);
    try testing.expectEqual(.prefer, s.settings.ask);
    var s2 = try parse_text(
        \\{"version":1,"settings":{"ask":"always"}}
    );
    defer s2.deinit(gpa);
    try testing.expectEqual(.on, s2.settings.ask);
}

test "state: missing fields and bad widths keep the defaults" {
    var s = try parse_text(
        \\{"version":1,"layout":{"chat_width":"nope","sidebar_w":-5,"right_hidden":true},"extra":1}
    );
    defer s.deinit(gpa);
    try testing.expectEqual(.comfortable, s.layout.chat_width);
    try testing.expectEqual(state_file.DEFAULT_SIDEBAR_W, s.layout.sidebar_w);
    try testing.expectEqual(state_file.DEFAULT_RIGHT_W, s.layout.right_w);
    try testing.expect(s.layout.right_hidden);
}

test "state: load and save, a corrupt file is kept as .bad" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Missing: the defaults.
    var s = try state_file.load(gpa, io, tmp.dir, ".", .{});
    try testing.expectEqual(state_file.defaults(.{}).layout, s.layout);
    _ = try state_file.toggle_pin(gpa, &s.pinned_projects, "/x");
    try state_file.save(gpa, io, tmp.dir, ".", &s);
    s.deinit(gpa);
    // The temp file was renamed away.
    try testing.expectEqual(0, try tmp_files(tmp.dir));
    s = try state_file.load(gpa, io, tmp.dir, ".", .{});
    try testing.expectEqual(1, s.pinned_projects.items.len);
    s.deinit(gpa);
    // Corrupt: the defaults, the file is kept as state.json.bad.
    try write_file(tmp.dir, "state.json", "{not json");
    s = try state_file.load(gpa, io, tmp.dir, ".", .{});
    try testing.expectEqual(0, s.pinned_projects.items.len);
    s.deinit(gpa);
    try testing.expect(!exists(tmp.dir, "state.json"));
    const bad = try read_file(tmp.dir, "state.json.bad");
    defer gpa.free(bad);
    try testing.expectEqualStrings("{not json", bad);
}

test "state: a save makes its folder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try state_file.save(gpa, io, tmp.dir, "a/b", &s);
    try testing.expect(exists(tmp.dir, "a/b/state.json"));
}

test "state: the save waits for the debounce" {
    // Nothing changed.
    try testing.expectEqual(null, state_file.save_wait(false, 1000, 5000));
    // Just changed: the full delay.
    try testing.expectEqual(500, state_file.save_wait(true, 1000, 1000).?);
    try testing.expectEqual(1, state_file.save_wait(true, 1000, 1499).?);
    // Due.
    try testing.expectEqual(0, state_file.save_wait(true, 1000, 1500).?);
    try testing.expectEqual(0, state_file.save_wait(true, 1000, 9000).?);
    // Another change restarts the wait.
    try testing.expectEqual(400, state_file.save_wait(true, 1400, 1500).?);
}

test "state: pins toggle" {
    var list: state_file.StringList = .empty;
    defer state_file.free_list(gpa, &list);
    try testing.expect(try state_file.toggle_pin(gpa, &list, "b"));
    try testing.expect(try state_file.toggle_pin(gpa, &list, "d"));
    try testing.expect(state_file.is_pinned(list.items, "b"));
    try testing.expect(!try state_file.toggle_pin(gpa, &list, "b"));
    try testing.expect(!state_file.is_pinned(list.items, "b"));
}

fn expect_order(expected: []const u32, s: *const State, keys: []const []const u8) !void {
    const order = try state_file.project_order(gpa, s, keys);
    defer gpa.free(order);
    try testing.expectEqualSlices(u32, expected, order);
}

fn expect_projects(expected: []const []const u8, s: *const State) !void {
    try testing.expectEqual(expected.len, s.projects.items.len);
    for (expected, s.projects.items) |want, got| try testing.expectEqualStrings(want, got);
}

test "state: the project order" {
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    // The order the project list gives.
    const keys = [_][]const u8{ "a", "b", "c", "d", "e" };
    // None added: as listed.
    try expect_order(&.{ 0, 1, 2, 3, 4 }, &s, &keys);
    try state_file.add_project(gpa, &s, "c");
    try state_file.add_project(gpa, &s, "e");
    // The newest on top.
    try state_file.add_project(gpa, &s, "a");
    // Listed already: it stays.
    try state_file.add_project(gpa, &s, "e");
    try expect_projects(&.{ "a", "e", "c" }, &s);
    // The rest after, as listed.
    try expect_order(&.{ 0, 4, 2, 1, 3 }, &s, &keys);
    _ = try state_file.toggle_pin(gpa, &s.pinned_projects, "c");
    // Pinned first.
    try expect_order(&.{ 2, 0, 4, 1, 3 }, &s, &keys);
    try testing.expect(try state_file.move_project(gpa, &s, "a", ""));
    try expect_projects(&.{ "e", "c", "a" }, &s);
    try testing.expect(try state_file.move_project(gpa, &s, "a", "e"));
    // There already.
    try testing.expect(!try state_file.move_project(gpa, &s, "a", "e"));
    try testing.expect(!try state_file.move_project(gpa, &s, "a", "a"));
    // Not listed yet: it joins.
    try testing.expect(try state_file.move_project(gpa, &s, "b", "c"));
    try expect_projects(&.{ "a", "e", "b", "c" }, &s);
    _ = try state_file.toggle_pin(gpa, &s.pinned_projects, "e");
    // The pinned ones by their place too.
    try expect_order(&.{ 4, 2, 0, 1, 3 }, &s, &keys);
    s.settings.projects_last = true;
    try state_file.add_project(gpa, &s, "d");
    try expect_projects(&.{ "a", "e", "b", "c", "d" }, &s);
    try expect_order(&.{}, &s, &.{});
}

test "state: unread" {
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    // Never opened: read.
    try testing.expect(!state_file.unread(&s, "/s", 100));
    try state_file.mark_visited(gpa, &s, "/s", 100);
    try testing.expect(!state_file.unread(&s, "/s", 100));
    try testing.expect(state_file.unread(&s, "/s", 101));
    try state_file.mark_visited(gpa, &s, "/s", 200);
    try testing.expect(!state_file.unread(&s, "/s", 101));
    try testing.expectEqual(1, s.last_visited.count());
}

test "state: jump index and chat width" {
    try testing.expectEqual(0, state_file.jump_index(1, 3).?);
    try testing.expectEqual(2, state_file.jump_index(3, 3).?);
    // Fewer rows than the digit.
    try testing.expectEqual(null, state_file.jump_index(4, 3));
    try testing.expectEqual(null, state_file.jump_index(0, 3));
    try testing.expectEqual(null, state_file.jump_index(9, 0));
    try testing.expectEqual(.wide, state_file.next_width(.comfortable));
    try testing.expectEqual(.full, state_file.next_width(.wide));
    try testing.expectEqual(.comfortable, state_file.next_width(.full));
}

test "state: a parse dedupes pins and rejects repeated keys" {
    // Repeated pins are list entries, not ambiguous object keys: they are deduplicated.
    var s = try parse_text(
        \\{"version":1,"pinned_projects":["/a","/b","/a",""],"pinned_sessions":["/x","/x"],"last_visited":{"/s":2}}
    );
    defer s.deinit(gpa);
    try testing.expectEqual(2, s.pinned_projects.items.len);
    try testing.expectEqualStrings("/b", s.pinned_projects.items[1]);
    try testing.expectEqual(1, s.pinned_sessions.items.len);
    try testing.expectEqual(1, s.last_visited.count());
    try testing.expectEqual(2, s.last_visited.get("/s").?);
    // A repeated object key at any depth: not a state file.
    for ([_][]const u8{
        \\{"version":1,"last_visited":{"/s":1,"/s":2}}
        ,
        \\{"version":1,"version":1}
        ,
        \\{"version":1,"settings":{"subagents_budget":{"unknown":true},"subagents_budget":{}}}
        ,
        \\{"version":1,"settings":{"subagents_budget":{"growth_cost":1,"growth_cost":2}}}
        ,
        \\{"version":1,"settings":{"subagents_budget":{"unknown":true}},"settings":{}}
        ,
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expect(rejected(text));
    }
}

test "state: a file over the size cap is not read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try gpa.alloc(u8, state_file.MAX_BYTES + 1);
    defer gpa.free(big);
    @memset(big, ' ');
    try testing.expect(rejected(big));
    // A valid file padded past the cap is not read either: kept as .bad, the defaults used.
    const padded = try std.mem.concat(gpa, u8, &.{
        "{\"version\":1,\"pinned_projects\":[\"/a\"]}",
        big,
    });
    defer gpa.free(padded);
    try write_file(tmp.dir, "state.json", padded);
    var s = try state_file.load(gpa, io, tmp.dir, ".", .{});
    defer s.deinit(gpa);
    try testing.expectEqual(0, s.pinned_projects.items.len);
    try testing.expect(exists(tmp.dir, "state.json.bad"));
}

test "state: a failed save leaves nothing behind and reports" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ro");
    var ro = try tmp.dir.openDir(io, "ro", .{ .iterate = true });
    defer ro.close(io);
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    _ = try state_file.toggle_pin(gpa, &s.pinned_projects, "/keep");
    // The file that must not be lost.
    try state_file.save(gpa, io, tmp.dir, "ro", &s);
    _ = try state_file.toggle_pin(gpa, &s.pinned_projects, "/new");
    if (@import("builtin").os.tag == .windows) {
        // The existing file cannot be a save directory. The original must survive.
        try testing.expectError(error.CannotSave, state_file.save(gpa, io, ro, "state.json", &s));
    } else {
        if (std.c.getuid() == 0) return; // Root can write to a read-only directory.
        try ro.setPermissions(io, .fromMode(0o500));
        defer ro.setPermissions(io, .fromMode(0o700)) catch |err| std.log.err(
            "restore ro: {t}",
            .{err},
        );
        try testing.expectError(error.CannotSave, state_file.save(gpa, io, tmp.dir, "ro", &s));
    }
    try testing.expectEqual(0, try tmp_files(ro));
    var got = try state_file.load(gpa, io, tmp.dir, "ro", .{});
    defer got.deinit(gpa);
    // The old file is intact.
    try testing.expectEqual(1, got.pinned_projects.items.len);
}

test "state: a failed rename removes the created file and preserves the target" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // A file cannot replace a nonempty directory. Temp creation and writing still succeed.
    try tmp.dir.createDir(io, "state.json", .default_dir);
    try write_file(tmp.dir, "state.json/keep", "original");
    var state = state_file.defaults(.{});
    defer state.deinit(gpa);
    try testing.expectError(error.CannotReplace, state_file.save(gpa, io, tmp.dir, ".", &state));
    const data = try read_file(tmp.dir, "state.json/keep");
    defer gpa.free(data);
    try testing.expectEqualStrings("original", data);
    try testing.expectEqual(0, try tmp_files(tmp.dir));
}

test "state: a save preserves a separately opened atomic file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pending = try tmp.dir.createFileAtomic(io, "state.json", .{ .replace = true });
    defer pending.deinit(io);
    try pending.file.writeStreamingAll(io, "other");
    var state = state_file.defaults(.{});
    defer state.deinit(gpa);
    try state_file.save(gpa, io, tmp.dir, ".", &state);
    try pending.replace(io);
    const data = try read_file(tmp.dir, "state.json");
    defer gpa.free(data);
    try testing.expectEqualStrings("other", data);
}

test "state: the retry delay doubles up to its cap" {
    try testing.expectEqual(2 * state_file.SAVE_DELAY_MS, state_file.retry_delay(0));
    try testing.expectEqual(2000, state_file.retry_delay(1000));
    // Capped: no spinning on a folder that stays read-only.
    try testing.expectEqual(
        state_file.RETRY_MAX_MS,
        state_file.retry_delay(state_file.RETRY_MAX_MS),
    );
}

test "state: the settings round trip" {
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    // Named: a new field cannot shift the others.
    s.settings = .{
        .full_access_quiet = false,
        .full_access_highlight_s = 30,
        .ui_scale = 120,
        .code_font = 16,
        .send = .cmd_enter,
        .word_edit_mode = .default,
        .notify = .system,
        .ask = .prefer,
        .ui_font = 15,
        .status_seeded = false,
        .projects_last = false,
        .no_tree_sitter = false,
        .contrast = 150,
        .diff_split = true,
        .diff_tree = true,
        .diff_no_wrap = false,
        .diff_show_ws = false,
        .diff_hide_tests = false,
        .images_folded = false,
        .wrap_lines = false,
        .tabs_wheel_reverse = true,
        .subagent_bar_bottom = false,
        .reduce_motion = true,
        .vsync_off = true,
        .spacing = .{
            .scale = 150,
            .message = 4,
            .footer = 10,
            .reply = 2,
            .run = 6,
            .tool_row = 1,
            .notice = 0,
            .queue = 8,
            .subagent_row = 22,
            .sidebar_icon = 18,
        },
        .subagents_max_session = 3,
        .subagents_extra = 2,
        .subagents_cleanup_s = 30,
        .vcs = .jj,
        .side_active_only = true,
        .stub_days = 7,
        .prewalk = true,
        .reopen_default = true,
        .update_check = true,
    };
    try state_file.set_font_name(gpa, &s.settings.font_ui, "Helvetica Neue");
    try state_file.set_font_name(gpa, &s.settings.font_code, "Menlo");
    try state_file.set_font_name(gpa, &s.settings.status_format, "{ctx} | {skills}");
    try state_file.set_font_name(gpa, &s.settings.mic_model, "whisper-turbo");
    try state_file.set_font_name(gpa, &s.settings.mic_language, "pt");
    try state_file.set_font_name(
        gpa,
        &s.settings.last_model,
        "claude-subscription/claude-opus-5-5",
    );
    try state_file.set_font_name(gpa, &s.settings.update_url, "https://example.com/version.json");
    s.settings.triggers[0] = .{ .symbol = '%', .action = .files };
    s.settings.triggers[4] = .{ .symbol = '#', .action = .bash };
    try state_file.set_project_mode(gpa, &s, "/p/a", .read_only);
    // Replaces; the key does not leak.
    try state_file.set_project_mode(gpa, &s, "/p/a", .ask);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var got = try parse_text(data);
    defer got.deinit(gpa);
    try testing.expectEqualDeep(s.settings, got.settings);
    // The server's settings are not in the state.
    try testing.expect(!contains(data, "default_mode"));
    try testing.expectEqual(.ask, state_file.project_mode(&got, "/p/a").?);
    // No mode of its own: the server's mode setting applies.
    try testing.expectEqual(null, state_file.project_mode(&got, "/other"));
}

test "state: sidebar_icon defaults when omitted and clamps out-of-range values" {
    var legacy = try parse_text(
        \\{"version":1,"settings":{"spacing":{"subagent_row":26}}}
    );
    defer legacy.deinit(gpa);
    try testing.expectEqual(26, legacy.settings.spacing.subagent_row);
    try testing.expectEqual(14, legacy.settings.spacing.sidebar_icon);

    var low = try parse_text(
        \\{"version":1,"settings":{"spacing":{"sidebar_icon":4}}}
    );
    defer low.deinit(gpa);
    try testing.expectEqual(state_file.SPACING_ICON_MIN, low.settings.spacing.sidebar_icon);

    var high = try parse_text(
        \\{"version":1,"settings":{"spacing":{"sidebar_icon":99}}}
    );
    defer high.deinit(gpa);
    try testing.expectEqual(state_file.SPACING_ICON_MAX, high.settings.spacing.sidebar_icon);

    var valid = try parse_text(
        \\{"version":1,"settings":{"spacing":{"sidebar_icon":16}}}
    );
    defer valid.deinit(gpa);
    try testing.expectEqual(16, valid.settings.spacing.sidebar_icon);
}
// The removed decision-model settings: an old file that has them loads; they are not saved again.
test "state: the decide settings are ignored" {
    var old = try parse_text(
        \\{"version":1,"settings":{"ui_scale":120,"prewalk":true,"decide_backend":"openrouter","decide_verify":20,"decide_step":300,"decide_run_done":80,"decide_plan":85,"decide_stop":0,"advisor":true,"jev_evidence_enabled":true}}
    );
    defer old.deinit(gpa);
    try testing.expectEqual(120, old.settings.ui_scale);
    try testing.expect(old.settings.prewalk);
    const data = try state_file.marshal(gpa, &old);
    defer gpa.free(data);
    for ([_][]const u8{ "decide_", "advisor", "jev_evidence" }) |key| {
        errdefer std.debug.print("{s} saved again\n", .{key});
        try testing.expect(!contains(data, key));
    }
}

test "state: an old file keeps the default settings, absurd values are clamped" {
    // A file from before the settings existed keeps the defaults.
    var old = try parse_text(
        \\{"version":1,"layout":{"sidebar_w":300}}
    );
    defer old.deinit(gpa);
    try testing.expectEqualDeep(state_file.defaults(.{}).settings, old.settings);
    try testing.expectEqual(300, old.layout.sidebar_w);
    // Absurd values go into range; a project mode that is not a mode is dropped.
    var bad = try parse_text(
        \\{"version":1,"settings":{"ui_scale":900,"code_font":1,"send":"cmd_enter",
        \\"word_edit_mode":"default","default_mode":9},"project_modes":{"/a":"full","/b":7}}
    );
    defer bad.deinit(gpa);
    try testing.expectEqual(state_file.UI_SCALE_MAX, bad.settings.ui_scale);
    try testing.expectEqual(state_file.CODE_FONT_MIN, bad.settings.code_font);
    try testing.expectEqual(.cmd_enter, bad.settings.send);
    try testing.expectEqual(.default, bad.settings.word_edit_mode);
    try testing.expectEqual(.full, state_file.project_mode(&bad, "/a").?);
    try testing.expectEqual(1, bad.project_modes.count());
}

test "state: keys of removed features load and are not saved again" {
    var s = try parse_text(
        \\{"version":1,"pi":{"compaction":{"reserveTokens":16384}},"extensions":{"off":["a"]},"proxy":{"on":true,"port":8080},"settings":{"compact_at":160000,"ui_scale":110,"vault_on":true,"vault_summary":"local","vault_model":"a/b","vault_url":"http://127.0.0.1:9/v1","vault_at":200000}}
    );
    defer s.deinit(gpa);
    try testing.expectEqual(110, s.settings.ui_scale);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    for ([_][]const u8{
        "\"pi\"",
        "\"extensions\"",
        "\"proxy\"",
        "\"compact_at\"",
        "\"vault_on\"",
        "\"vault_summary\"",
        "\"vault_model\"",
        "\"vault_url\"",
        "\"vault_at\"",
    }) |key| {
        errdefer std.debug.print("{s} saved again\n", .{key});
        try testing.expect(!contains(data, key));
    }
}

test "state: unknown enum names keep the file" {
    // An unknown name keeps the default (a project's mode: dropped); nothing else is lost.
    var s = try parse_text(
        \\{"version":1,"pinned_projects":["/p"],"layout":{"sidebar_w":300,"chat_width":"huge"},
        \\"settings":{"default_mode":"x","send":"y","word_edit_mode":"z","notify":"system",
        \\"ui_scale":110},"project_modes":{"/a":"full","/b":"future_mode"}}
    );
    defer s.deinit(gpa);
    try testing.expectEqual(.enter, s.settings.send);
    try testing.expectEqual(.granular, s.settings.word_edit_mode);
    try testing.expectEqual(.system, s.settings.notify);
    try testing.expectEqual(110, s.settings.ui_scale);
    try testing.expectEqual(.comfortable, s.layout.chat_width);
    try testing.expectEqual(300, s.layout.sidebar_w);
    try testing.expectEqual(1, s.pinned_projects.items.len);
    try testing.expectEqual(1, s.project_modes.count());
    try testing.expectEqual(.full, state_file.project_mode(&s, "/a").?);
    // Still not a state file when it is not an object.
    try testing.expect(rejected("[1]"));
}

test "state: mode names" {
    for (std.enums.values(state_file.SecurityMode)) |mode| {
        try testing.expectEqual(mode, state_file.mode_parse(state_file.mode_name(mode)).?);
    }
    try testing.expectEqual(null, state_file.mode_parse("nope"));
    try testing.expectEqualStrings("read-only", state_file.mode_name(.read_only));
}

test "state: null and mistyped fields keep the file" {
    // Null enums and fields of the wrong JSON type keep their default; every other field stays.
    var s = try parse_text(
        \\{"version":1,"pinned_projects":["/p"],"layout":{"sidebar_w":"wide","chat_width":null,"sidebar_hidden":1,"right_w":333},"settings":{"default_mode":null,"send":true,"notify":null,"ui_scale":"big","code_font":null,"default_mode_x":1},"project_modes":{"/a":"full","/b":null,"/c":false}}
    );
    defer s.deinit(gpa);
    const d = state_file.defaults(.{});
    try testing.expectEqualDeep(d.settings, s.settings);
    try testing.expectEqual(d.layout.sidebar_w, s.layout.sidebar_w);
    try testing.expectEqual(d.layout.chat_width, s.layout.chat_width);
    try testing.expectEqual(false, s.layout.sidebar_hidden);
    try testing.expectEqual(333, s.layout.right_w);
    try testing.expectEqual(1, s.pinned_projects.items.len);
    try testing.expectEqual(1, s.project_modes.count());
    try testing.expectEqual(.full, state_file.project_mode(&s, "/a").?);
    // A fraction where an integer goes: that field only.
    var f = try parse_text(
        \\{"version":1,"settings":{"ui_scale":110.5,"code_font":14}}
    );
    defer f.deinit(gpa);
    try testing.expectEqual(d.settings.ui_scale, f.settings.ui_scale);
    try testing.expectEqual(14, f.settings.code_font);
}

test "state: hidden projects" {
    var s = try parse_text(
        \\{"version":1,"hidden_projects":["/a","/b","/a",""]}
    );
    defer s.deinit(gpa);
    // Deduplicated, the empty one dropped.
    try testing.expectEqual(2, s.hidden_projects.items.len);
    try testing.expect(state_file.is_hidden(&s, "/a", "/x"));
    // The open project is never hidden.
    try testing.expect(!state_file.is_hidden(&s, "/a", "/a"));
    try testing.expect(!state_file.is_hidden(&s, "/c", "/x"));
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var got = try parse_text(data);
    defer got.deinit(gpa);
    try testing.expectEqual(2, got.hidden_projects.items.len);
    // Absent in an old file; mistyped values keep the rest of the file.
    var old = try parse_text(
        \\{"version":1,"pinned_projects":["/p"]}
    );
    defer old.deinit(gpa);
    try testing.expectEqual(0, old.hidden_projects.items.len);
    for ([_][]const u8{
        \\"hidden_projects":"/a"
        ,
        \\"hidden_projects":null
        ,
        \\"hidden_projects":["/a",1,null,{"x":1}]
        ,
    }) |bad| {
        const text = try std.mem.concat(gpa, u8, &.{
            "{\"version\":1,\"pinned_projects\":[\"/p\"],",
            bad,
            "}",
        });
        defer gpa.free(text);
        var b = try parse_text(text);
        defer b.deinit(gpa);
        try testing.expectEqual(1, b.pinned_projects.items.len);
        try testing.expect(b.hidden_projects.items.len <= 1);
    }
}

test "state: trigger settings" {
    // An old file (no triggers) keeps the defaults.
    var old = try parse_text(
        \\{"version":1,"settings":{"ui_scale":110}}
    );
    defer old.deinit(gpa);
    try testing.expectEqual(state_file.TRIGGERS_DEFAULT, old.settings.triggers);
    // A valid table of the user's is kept.
    var good = try parse_text(
        \\{"version":1,"settings":{"triggers":[{"symbol":37,"action":"files"},{"symbol":47,"action":"commands"},{"symbol":36,"action":"skills"},{"symbol":33,"action":"off"},{"symbol":35,"action":"bash"}]}}
    );
    defer good.deinit(gpa);
    try testing.expectEqual(
        state_file.Trigger{ .symbol = '%', .action = .files },
        good.settings.triggers[0],
    );
    try testing.expectEqual(
        state_file.Trigger{ .symbol = '!', .action = .off },
        good.settings.triggers[3],
    );
    try testing.expectEqual(
        state_file.Trigger{ .symbol = '#', .action = .bash },
        good.settings.triggers[4],
    );
    // An unknown action name, a wrong length, a mistyped symbol: the defaults; the rest stays.
    for ([_][]const u8{
        \\{"version":1,"settings":{"ui_scale":110,"triggers":[{"symbol":64,"action":"teleport"},{"symbol":47,"action":"commands"},{"symbol":36,"action":"skills"},{"symbol":33,"action":"bash"},{"symbol":35,"action":"off"}]}}
        ,
        \\{"version":1,"settings":{"ui_scale":110,"triggers":[{"symbol":64,"action":"files"}]}}
        ,
        \\{"version":1,"settings":{"ui_scale":110,"triggers":"@"}}
        ,
        \\{"version":1,"settings":{"ui_scale":110,"triggers":[{"symbol":"@","action":"files"},{"symbol":47,"action":"commands"},{"symbol":36,"action":"skills"},{"symbol":33,"action":"bash"},{"symbol":35,"action":"off"}]}}
        ,
    }) |bad| {
        var s = try parse_text(bad);
        defer s.deinit(gpa);
        try testing.expectEqual(state_file.TRIGGERS_DEFAULT, s.settings.triggers);
        try testing.expectEqual(110, s.settings.ui_scale);
    }
    // A repeated or alphanumeric symbol resets the table.
    var repeated = try parse_text(
        \\{"version":1,"settings":{"triggers":[{"symbol":64,"action":"files"},{"symbol":64,"action":"commands"},{"symbol":36,"action":"skills"},{"symbol":33,"action":"bash"},{"symbol":35,"action":"off"}]}}
    );
    defer repeated.deinit(gpa);
    try testing.expectEqual(state_file.TRIGGERS_DEFAULT, repeated.settings.triggers);
    var alphanumeric = try parse_text(
        \\{"version":1,"settings":{"triggers":[{"symbol":97,"action":"files"},{"symbol":47,"action":"commands"},{"symbol":36,"action":"skills"},{"symbol":33,"action":"bash"},{"symbol":35,"action":"off"}]}}
    );
    defer alphanumeric.deinit(gpa);
    try testing.expectEqual(state_file.TRIGGERS_DEFAULT, alphanumeric.settings.triggers);
}

test "state: font settings" {
    // An old file has the system fonts and 14 pt.
    var old = try parse_text(
        \\{"version":1,"settings":{"ui_scale":110}}
    );
    defer old.deinit(gpa);
    try testing.expectEqual(14, old.settings.ui_font);
    try testing.expectEqualStrings("", old.settings.font_ui);
    try testing.expectEqualStrings("", old.settings.font_code);
    // A size out of range, a family that is not a string, a control character: repaired.
    var bad = try parse_text(
        \\{"version":1,"settings":{"ui_font":99,"font_ui":7,"font_code":"Me\u0007nlo"}}
    );
    defer bad.deinit(gpa);
    try testing.expectEqual(state_file.UI_FONT_MAX, bad.settings.ui_font);
    try testing.expectEqualStrings("", bad.settings.font_ui);
    try testing.expectEqualStrings("", bad.settings.font_code);
    try testing.expectEqual(13, bad.settings.code_font);
    const long: [state_file.FONT_NAME_MAX + 1]u8 = @splat('x');
    try testing.expect(!state_file.font_name_ok(&long));
    try testing.expect(state_file.font_name_ok("JetBrainsMono Nerd Font"));
    try testing.expect(state_file.font_name_ok("ヒラギノ角ゴ"));
    // set_font_name owns a copy.
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try state_file.set_font_name(gpa, &s.settings.font_code, "Menlo");
    try state_file.set_font_name(gpa, &s.settings.font_code, "Monaco");
    try testing.expectEqualStrings("Monaco", s.settings.font_code);
    try state_file.set_font_name(gpa, &s.settings.font_code, "");
    try testing.expectEqualStrings("", s.settings.font_code);
}

test "state: opened projects" {
    var s = try parse_text(
        \\{"version":1,"pinned_projects":["/p"]}
    );
    defer s.deinit(gpa);
    // An old file without projects lists every project.
    try testing.expect(!state_file.is_hidden(&s, "/z", "/x"));
    try state_file.seed_projects(gpa, &s, "/x");
    // The pinned ones and the launch folder.
    try testing.expectEqual(2, s.projects.items.len);
    // A project never opened is not listed.
    try testing.expect(state_file.is_hidden(&s, "/z", "/x"));
    try testing.expect(!state_file.is_hidden(&s, "/p", "/y"));
    // The open project is always listed.
    try testing.expect(!state_file.is_hidden(&s, "/z", "/z"));
    // Again: no duplicate; the pinned ones do not join again once there are projects.
    try state_file.seed_projects(gpa, &s, "/x");
    try testing.expectEqual(2, s.projects.items.len);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var back = try parse_text(data);
    defer back.deinit(gpa);
    try testing.expectEqual(2, back.projects.items.len);
}

test "state: hidden statuses are seeded once" {
    var s = try parse_text(
        \\{"version":1,"hidden_status":["voice","ponytail","voice",3]}
    );
    defer s.deinit(gpa);
    // Deduplicated, a non-string dropped (the rest of the file stays).
    try testing.expectEqual(2, s.hidden_status.items.len);
    try testing.expect(state_file.is_pinned(s.hidden_status.items, "ponytail"));
    try testing.expect(try state_file.seed_hidden_status(gpa, &s));
    try testing.expectEqual(2, s.hidden_status.items.len);
    while (s.hidden_status.pop()) |item| gpa.free(item);
    // Once: an item the user shows again stays shown.
    try testing.expect(!try state_file.seed_hidden_status(gpa, &s));
    try testing.expectEqual(0, s.hidden_status.items.len);
}

test "state: status row formats" {
    // Overrides are strings only (a number, a null, a non-object are dropped; the rest of the
    // file stays); an emoji key survives.
    var s = try parse_text(
        \\{"version":1,"settings":{"status_format":"{cost}"},"status_formats_project":{"/p":"{ctx}","/q":3,"/r":null,"/e":"","/\ud83d\ude00":"{model}"},"status_formats_model":"x","pinned_projects":["/p"]}
    );
    defer s.deinit(gpa);
    try testing.expectEqualStrings("{cost}", s.settings.status_format);
    // "/e": "" is no override.
    try testing.expectEqual(2, s.status_formats_project.count());
    try testing.expectEqualStrings("{model}", s.status_formats_project.get("/😀").?);
    try testing.expectEqual(0, s.status_formats_model.count());
    try testing.expectEqual(1, s.pinned_projects.items.len);
    // Precedence: the project, then the model, then the default.
    try state_file.set_status_override(gpa, &s.status_formats_model, "anthropic/opus", "{usage}");
    try testing.expectEqualStrings("{ctx}", state_file.status_format(&s, "/p", "anthropic/opus"));
    try testing.expectEqualStrings("{usage}", state_file.status_format(&s, "/x", "anthropic/opus"));
    try testing.expectEqualStrings("{cost}", state_file.status_format(&s, "/x", "other/m"));
    // "" removes.
    try state_file.set_status_override(gpa, &s.status_formats_project, "/p", "");
    try testing.expectEqualStrings("{usage}", state_file.status_format(&s, "/p", "anthropic/opus"));
    // Replaces; nothing leaks.
    try state_file.set_status_override(gpa, &s.status_formats_model, "anthropic/opus", "{branch}");
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var back = try parse_text(data);
    defer back.deinit(gpa);
    try testing.expectEqualStrings("{branch}", back.status_formats_model.get("anthropic/opus").?);
    try testing.expectEqualStrings("{model}", back.status_formats_project.get("/😀").?);
    // A format with a control character falls back to the default.
    var bad = try parse_text(
        \\{"version":1,"settings":{"status_format":"a\u0007b"}}
    );
    defer bad.deinit(gpa);
    try testing.expectEqualStrings("", bad.settings.status_format);
}

test "state: mic settings are lenient" {
    var old = try parse_text(
        \\{"version":1,"settings":{}}
    );
    defer old.deinit(gpa);
    try testing.expectEqualStrings("", old.settings.mic_model);
    // An unknown backend, a path and a non-string are repaired.
    var bad = try parse_text(
        \\{"version":1,"settings":{"mic_backend":"dictation","mic_model":"../x","mic_language":7}}
    );
    defer bad.deinit(gpa);
    try testing.expectEqualStrings("", bad.settings.mic_model);
    try testing.expectEqualStrings("", bad.settings.mic_language);
    var good = try parse_text(
        \\{"version":1,"settings":{"mic_backend":"local","mic_model":"parakeet-v3","mic_language":"pt"}}
    );
    defer good.deinit(gpa);
    try testing.expectEqualStrings("parakeet-v3", good.settings.mic_model);
    try testing.expectEqualStrings("pt", good.settings.mic_language);
}

test "state: independent theme selections" {
    var s = try parse_text(
        \\{"version":1,"settings":{"theme_ui":"targino","theme_code":"file:custom.json"}}
    );
    defer s.deinit(gpa);
    try testing.expectEqualStrings("targino", s.settings.theme_ui);
    try testing.expectEqualStrings("file:custom.json", s.settings.theme_code);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var round = try parse_text(data);
    defer round.deinit(gpa);
    try testing.expectEqualStrings(s.settings.theme_ui, round.settings.theme_ui);
    try testing.expectEqualStrings(s.settings.theme_code, round.settings.theme_code);
    const long_id = "file:" ++ @as([250]u8, @splat('a')) ++ ".json";
    try state_file.set_font_name(gpa, &s.settings.theme_code, long_id);
    const long_data = try state_file.marshal(gpa, &s);
    defer gpa.free(long_data);
    var long_round = try parse_text(long_data);
    defer long_round.deinit(gpa);
    try testing.expectEqualStrings(long_id, long_round.settings.theme_code);
    try testing.expect(!state_file.theme_id_ok(&@as([261]u8, @splat('a'))));
    try testing.expect(!state_file.theme_id_ok("file:bad\n.json"));
    try testing.expect(!state_file.theme_id_ok("file:bad\u{85}.json"));
    try testing.expect(!state_file.theme_id_ok("\xff"));
    var old = try parse_text(
        \\{"version":1}
    );
    defer old.deinit(gpa);
    try testing.expectEqualStrings("", old.settings.theme_ui);
    try testing.expectEqualStrings("", old.settings.theme_code);
}

test "state: contrast is clamped" {
    var s = try parse_text(
        \\{"version":1}
    );
    defer s.deinit(gpa);
    // An older file: the default.
    try testing.expectEqual(100, s.settings.contrast);
    var s2 = try parse_text(
        \\{"version":1,"settings":{"contrast":999}}
    );
    defer s2.deinit(gpa);
    try testing.expectEqual(state_file.CONTRAST_MAX, s2.settings.contrast);
}

// Reduce motion: a file without the key takes the system's setting; the file's own value wins.
test "state: reduce motion defaults to the system's" {
    for ([_]bool{ false, true }) |system| {
        var s = try state_file.parse(gpa,
            \\{"version":1}
        , .{ .reduce_motion = system });
        defer s.deinit(gpa);
        try testing.expectEqual(system, s.settings.reduce_motion);
    }
    var s2 = try parse_text(
        \\{"version":1,"settings":{"reduce_motion":true}}
    );
    defer s2.deinit(gpa);
    try testing.expect(s2.settings.reduce_motion);
}

test "state: session names and folds" {
    // Names are strings only, folds are bools only (other entries are dropped; the rest stays).
    var s = try parse_text(
        \\{"version":1,"session_names":{"/s/a.jsonl":"Auth work","/s/b.jsonl":3,"/s/c.jsonl":""},"folded":{"/p":true,"/q":false,"/r":"x"},"pinned_projects":["/p"]}
    );
    defer s.deinit(gpa);
    try testing.expectEqual(1, s.session_names.count());
    try testing.expectEqualStrings("Auth work", s.session_names.get("/s/a.jsonl").?);
    try testing.expectEqual(2, s.folded.count());
    try testing.expect(s.folded.get("/p").?);
    try testing.expect(!s.folded.get("/q").?);
    try testing.expectEqual(1, s.pinned_projects.items.len);
    try state_file.set_folded(gpa, &s, "/q", true);
    try state_file.set_folded(gpa, &s, state_file.NO_PROJECT, false);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var back = try parse_text(data);
    defer back.deinit(gpa);
    try testing.expect(back.folded.get("/q").?);
    try testing.expectEqual(false, back.folded.get(state_file.NO_PROJECT).?);
    try testing.expectEqualStrings("Auth work", back.session_names.get("/s/a.jsonl").?);
}

test "state: a project's auto skills replace the global ones" {
    // Lists of strings only; a project's own list (even empty) replaces the global one there.
    var s = try parse_text(
        \\{"version":1,"auto_skills":["odin",3,"go"],"auto_skills_project":{"/p":["pdf"],"/e":[],"/bad":"x"}}
    );
    defer s.deinit(gpa);
    try testing.expectEqual(2, state_file.auto_skills(&s, "/other").len);
    try testing.expectEqualStrings("pdf", state_file.auto_skills(&s, "/p")[0]);
    try testing.expectEqual(0, state_file.auto_skills(&s, "/e").len);
    try testing.expect(!s.auto_skills_project.contains("/bad"));
    // Its own list starts as a copy of the global one.
    try state_file.auto_skill_set(gpa, &s, "/q", "pdf", true);
    try testing.expectEqual(3, state_file.auto_skills(&s, "/q").len);
    try state_file.auto_skill_set(gpa, &s, "", "odin", false);
    try testing.expectEqual(1, state_file.auto_skills(&s, "/other").len);
    try testing.expectEqual(3, state_file.auto_skills(&s, "/q").len);
    try state_file.auto_skills_own(gpa, &s, "/q", false);
    try testing.expectEqual(1, state_file.auto_skills(&s, "/q").len);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var back = try parse_text(data);
    defer back.deinit(gpa);
    try testing.expectEqual(2, back.auto_skills_project.count());
    try testing.expectEqualStrings("go", back.auto_skills.items[0]);
}

test "state: retired setting keys are ignored" {
    var s = try parse_text(
        "{\"version\":1,\"settings\":{\"driver\":\"claude\"," ++
            "\"retired_text\":\"x\",\"retired_profile\":\"none\",\"ui_scale\":120}}",
    );
    defer s.deinit(gpa);
    try testing.expectEqual(120, s.settings.ui_scale);
}

// Load and save on disk, not only parse: added fields must not quarantine a version-1 state.
// Unknown fields are read past, not kept on save.
test "state: an old state reopens and takes a new draft" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const fixture =
        \\{"version":1,"pinned_projects":["/fixture/project"],"pinned_sessions":["/fixture/native.jsonl"],"layout":{"sidebar_w":300,"chat_width":"future_width"},"settings":{"ui_scale":110,"default_mode":"future_mode","future_setting":{"enabled":true}},"drafts":[{"key":"/fixture/native.jsonl","text":"old draft","caret":3,"at":1}],"future_metadata":{"schema":99,"opaque":[null,1,"keep until save"]}}
    ;
    try write_file(tmp.dir, "state.json", fixture);
    var s = try state_file.load(gpa, io, tmp.dir, ".", .{});
    defer s.deinit(gpa);
    try testing.expectEqual(300, s.layout.sidebar_w);
    try testing.expectEqual(state_file.defaults(.{}).layout.chat_width, s.layout.chat_width);
    try testing.expectEqual(110, s.settings.ui_scale);
    try testing.expectEqual(1, s.pinned_sessions.items.len);
    try testing.expectEqualStrings("/fixture/native.jsonl", s.pinned_sessions.items[0]);
    var old = drafts.get(&s, "/fixture/native.jsonl").?;
    try testing.expectEqualStrings("old draft", old.text);
    try testing.expectEqual(3, old.caret);
    const before = try read_file(tmp.dir, "state.json");
    defer gpa.free(before);
    // A load does not write a supported state.
    try testing.expectEqualStrings(fixture, before);
    try testing.expect(!exists(tmp.dir, "state.json.bad"));
    const key = try drafts.key_of(gpa, "", "/fixture/project");
    defer gpa.free(key);
    try testing.expect(try drafts.put(gpa, &s, key, "new session draft", 4, 2));
    try state_file.save(gpa, io, tmp.dir, ".", &s);
    s.deinit(gpa);
    s = try state_file.load(gpa, io, tmp.dir, ".", .{});
    try testing.expectEqual(300, s.layout.sidebar_w);
    try testing.expectEqual(110, s.settings.ui_scale);
    try testing.expectEqual(1, s.pinned_projects.items.len);
    try testing.expectEqualStrings("/fixture/project", s.pinned_projects.items[0]);
    old = drafts.get(&s, "/fixture/native.jsonl").?;
    try testing.expectEqualStrings("old draft", old.text);
    try testing.expectEqual(3, old.caret);
    const fresh = drafts.get(&s, key).?;
    try testing.expectEqualStrings("new session draft", fresh.text);
    try testing.expectEqual(4, fresh.caret);
    const after = try read_file(tmp.dir, "state.json");
    defer gpa.free(after);
    try testing.expect(!contains(after, "\"future_metadata\""));
    try testing.expect(!contains(after, "\"future_setting\""));
    try testing.expect(!exists(tmp.dir, "state.json.bad"));
    try testing.expectEqual(0, try tmp_files(tmp.dir));
}

// A newer version is not an added field: the exact bytes go to .bad, and a later save makes a
// usable state.
test "state: a future version is kept as .bad and a new state is saved" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const fixture =
        \\{"version":999,"pinned_projects":["/future"],"future_metadata":{"schema":99}}
    ;
    try write_file(tmp.dir, "state.json", fixture);
    var s = try state_file.load(gpa, io, tmp.dir, ".", .{});
    defer s.deinit(gpa);
    try testing.expectEqual(0, s.pinned_projects.items.len);
    try testing.expect(!exists(tmp.dir, "state.json"));
    _ = try state_file.toggle_pin(gpa, &s.pinned_projects, "/current");
    try state_file.save(gpa, io, tmp.dir, ".", &s);
    s.deinit(gpa);
    s = try state_file.load(gpa, io, tmp.dir, ".", .{});
    try testing.expectEqual(1, s.pinned_projects.items.len);
    try testing.expectEqualStrings("/current", s.pinned_projects.items[0]);
    const bad = try read_file(tmp.dir, "state.json.bad");
    defer gpa.free(bad);
    try testing.expectEqualStrings(fixture, bad);
    try testing.expectEqual(0, try tmp_files(tmp.dir));
}

test "state: the full access highlight settings" {
    var s = try parse_text(
        \\{"version":1}
    );
    defer s.deinit(gpa);
    try testing.expect(s.settings.full_access_quiet);
    try testing.expectEqual(10, s.settings.full_access_highlight_s);
    s.settings.full_access_quiet = false;
    s.settings.full_access_highlight_s = 23;
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var round = try parse_text(data);
    defer round.deinit(gpa);
    try testing.expect(!round.settings.full_access_quiet);
    try testing.expectEqual(23, round.settings.full_access_highlight_s);
    for ([_][2]i32{ .{ -1, 1 }, .{ 0, 1 }, .{ 1, 1 }, .{ 300, 300 }, .{ 999, 300 } }) |case| {
        s.settings.full_access_highlight_s = case[0];
        state_file.settings_clamp(&s.settings);
        try testing.expectEqual(case[1], s.settings.full_access_highlight_s);
    }
}

// The weekly quota confirm line: 80 when the file has none; 0 (off) and other values survive a
// save; a value out of range is clamped.
test "state: the subagent quota confirm setting" {
    try testing.expectEqual(80, state_file.defaults(.{}).settings.subagent_quota_confirm);
    const cases = [_]struct { []const u8, i32 }{
        .{ "{\"version\":1}", 80 },
        .{ "{\"version\":1,\"settings\":{}}", 80 },
        .{ "{\"version\":1,\"settings\":{\"subagent_quota_confirm\":0}}", 0 },
        .{ "{\"version\":1,\"settings\":{\"subagent_quota_confirm\":90}}", 90 },
        .{ "{\"version\":1,\"settings\":{\"subagent_quota_confirm\":500}}", 100 },
        .{ "{\"version\":1,\"settings\":{\"subagent_quota_confirm\":-5}}", 0 },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var s = try parse_text(case[0]);
        defer s.deinit(gpa);
        try testing.expectEqual(case[1], s.settings.subagent_quota_confirm);
        const data = try state_file.marshal(gpa, &s);
        defer gpa.free(data);
        var again = try parse_text(data);
        defer again.deinit(gpa);
        try testing.expectEqual(case[1], again.settings.subagent_quota_confirm);
    }
}

// The server owns these settings (server/src/settings): a state file that has them loads, they
// are not read, and a save never writes them.
test "state: the server's settings in a state file are ignored and not saved" {
    const json = "{\"version\":1,\"settings\":{\"tools_mode\":\"codemode\"," ++
        "\"codemode_preferred\":false,\"default_mode\":\"full\",\"ctx\":{\"main\":{\"at\":1}," ++
        "\"subagents\":{\"at\":190000,\"keep\":120000}},\"search\":\"rg\"," ++
        "\"start_at\":\"git_root\",\"subagents_budget\":{\"rounds\":4}," ++
        "\"default_model\":\"zai/glm-5\",\"fallback_model\":\"openai-chatgpt/gpt-6\"," ++
        "\"ui_scale\":110},\"tools_mode_models\":{\"p/m\":\"codemode\"}}";
    var s = try parse_text(json);
    defer s.deinit(gpa);
    // The rest of the state is read.
    try testing.expectEqual(110, s.settings.ui_scale);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    for ([_][]const u8{
        "tools_mode",
        "codemode_preferred",
        "default_mode",
        "\"ctx\"",
        "\"search\"",
        "start_at",
        "subagents_budget",
        "default_model",
        "zai/glm-5",
        "fallback_model",
        "openai-chatgpt/gpt-6",
    }) |key| {
        errdefer std.debug.print("{s} saved\n", .{key});
        try testing.expect(!contains(data, key));
    }
}

// codemode_preferred is the server's: whatever its value in a state file, the theme ids beside it
// load and survive a save, and the preference is not saved.
test "state: the codemode preference beside the theme ids" {
    for ([_][]const u8{
        \\{"version":1}
        ,
        \\{"version":1,"settings":{}}
        ,
        \\{"version":1,"settings":{"codemode_preferred":42}}
        ,
        \\{"version":1,"settings":{"codemode_preferred":true}}
        ,
        \\{"version":1,"settings":{"codemode_preferred":false}}
        ,
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        var s = try parse_text(text);
        defer s.deinit(gpa);
        const data = try state_file.marshal(gpa, &s);
        defer gpa.free(data);
        var again = try parse_text(data);
        defer again.deinit(gpa);
        try testing.expect(!contains(data, "codemode_preferred"));
        try testing.expectEqualStrings("", s.settings.theme_ui);
        try testing.expectEqualStrings("", s.settings.theme_code);
    }
    var combined = try parse_text(
        \\{"version":1,"settings":{"theme_ui":"targino","theme_code":"file:Custom.json","codemode_preferred":false}}
    );
    defer combined.deinit(gpa);
    const data = try state_file.marshal(gpa, &combined);
    defer gpa.free(data);
    var again = try parse_text(data);
    defer again.deinit(gpa);
    try testing.expectEqualStrings("targino", again.settings.theme_ui);
    try testing.expectEqualStrings("file:Custom.json", again.settings.theme_code);
    try testing.expect(!contains(data, "codemode_preferred"));
}

test "state: notify_attention_only defaults false and round-trips" {
    var empty = try parse_text("{\"version\":1}");
    defer empty.deinit(gpa);
    try testing.expect(!empty.settings.notify_attention_only);

    var enabled = try parse_text(
        \\{"version":1,"settings":{"notify":"system","notify_attention_only":true}}
    );
    defer enabled.deinit(gpa);
    try testing.expectEqual(.system, enabled.settings.notify);
    try testing.expect(enabled.settings.notify_attention_only);

    const data = try state_file.marshal(gpa, &enabled);
    defer gpa.free(data);
    var again = try parse_text(data);
    defer again.deinit(gpa);
    try testing.expect(again.settings.notify_attention_only);
}
