const std = @import("std");
const testing = std.testing;
const storage = @import("state_store.zig");
const Store = storage.Store;
const State = storage.schema.State;
const io = testing.io;

const paths = @import("state_paths");
const App = @import("ymir_app").App;
const gpa = testing.allocator;
const Persistence = storage.Persistence;

fn quiet_warnings() std.log.Level {
    const previous = testing.log_level;
    testing.log_level = .err;
    return previous;
}

const Fixture = struct {
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,
    root: [:0]const u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);
        var env: std.process.Environ.Map = .init(gpa);
        errdefer env.deinit();
        const keys = [_][]const u8{ "HOME", "USERPROFILE", "LOCALAPPDATA", "TMPDIR", "TEMP" };
        for (keys) |key| try env.put(key, root);
        try env.put("YMIR_STATE_DIR", root);
        return .{ .tmp = tmp, .env = env, .root = root };
    }

    fn deinit(f: *Fixture) void {
        gpa.free(f.root);
        f.env.deinit();
        f.tmp.cleanup();
    }
};

test "view keep: restart restores the terminal tab, not the old shell" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        var p = try Persistence.open(gpa, io, &f.env, false);
        defer p.close(io);
        var app: App = .init(gpa);
        defer app.deinit();
        try p.restore(&app, f.root);
        try app.set_current("root");
        try app.update_subagent(.{ .session = "subagent", .state = "running" });
        app.open_subagent(0);
        try app.terminals.open();
        try app.terminals.open();
        try p.save(io, gpa, &app, f.root);
    }
    var p = try Persistence.open(gpa, io, &f.env, false);
    defer p.close(io);
    var app: App = .init(gpa);
    defer app.deinit();
    try p.restore(&app, f.root);
    try app.set_current("root");
    try app.update_subagent(.{ .session = "subagent", .state = "running" });
    app.open_subagent(0);
    const tab = app.terminals.active() orelse return error.NoTerminal;
    try testing.expectEqual(2, @backingInt(tab.id));
    try testing.expect(tab.state != .opening and tab.state != .running);
}

test "view keep: restart restores changed card and notice folds" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        var p = try Persistence.open(gpa, io, &f.env, false);
        defer p.close(io);
        var app: App = .init(gpa);
        defer app.deinit();
        try p.restore(&app, f.root);
        try app.set_current("root");
        try app.update_subagent(.{ .session = "subagent", .state = "running" });
        app.open_subagent(0);
        try app.subagent_view.card_folds.put(gpa, 0xffffffffffffffff, false);
        try app.subagent_view.notice_open.put(gpa, 4, 3);
        try app.subagent_view.user_folds.user_more_set(gpa, 7, 2);
        try p.save(io, gpa, &app, f.root);
    }
    var p = try Persistence.open(gpa, io, &f.env, false);
    defer p.close(io);
    var app: App = .init(gpa);
    defer app.deinit();
    try p.restore(&app, f.root);
    try app.set_current("root");
    try app.update_subagent(.{ .session = "subagent", .state = "running" });
    app.open_subagent(0);
    try testing.expectEqual(false, app.subagent_view.card_folds.get(0xffffffffffffffff));
    try testing.expectEqual(3, app.subagent_view.notice_open.get(4));
    try testing.expectEqual(2, app.subagent_view.user_folds.user_more(7));
}

test "view keep: restart restores the active subagent surface and file" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        var p = try Persistence.open(gpa, io, &f.env, false);
        defer p.close(io);
        var app: App = .init(gpa);
        defer app.deinit();
        try p.restore(&app, f.root);
        try app.set_current("root");
        try app.update_subagent(.{ .session = "subagent", .state = "running" });
        app.open_subagent(0);
        app.diff.surface = .files;
        try testing.expect(app.files.open(.{ .path = "README.md" }));
        app.diff.file_shown = true;
        try p.save(io, gpa, &app, f.root);
    }
    var p = try Persistence.open(gpa, io, &f.env, false);
    defer p.close(io);
    var app: App = .init(gpa);
    defer app.deinit();
    try p.restore(&app, f.root);
    try app.set_current("root");
    try app.update_subagent(.{ .session = "subagent", .state = "running" });
    app.open_subagent(0);
    try testing.expectEqual(.files, app.diff.surface);
    try testing.expect(app.diff.file_shown);
    try testing.expectEqualStrings("README.md", app.files.open_path() orelse return error.NoFile);
}

test "GUI state: a saved image draft reaches the next prompt after reopen" {
    var f = try Fixture.init();
    defer f.deinit();
    const data = "\x89PNG\r\n\x1a\n" ++ "image draft";
    const base64 = "iVBORw0KGgppbWFnZSBkcmFmdA==";
    const jpeg = "\xff\xd8\xff";
    const literal = "Type [Image #2] before the attachments: ";
    const expected = literal ++ "[Image #1] [Image #2]";
    {
        var p = try Persistence.open(gpa, io, &f.env, false);
        defer p.close(io);
        var app = App.init(gpa);
        defer app.deinit();
        try p.restore(&app, f.root);
        try app.switch_session("s_draft", .created);
        var buffer: [256]u8 = undefined;
        const chip = try app.composer.images.insert(gpa, &buffer, .{
            .data = data,
            .source = "blue.png",
            .text = "",
            .caret = 0,
        });
        var next_buffer: [256]u8 = undefined;
        const next_chip = try app.composer.images.insert(gpa, &next_buffer, .{
            .data = jpeg,
            .source = "orange.jpeg",
            .text = chip,
            .caret = @intCast(chip.len),
        });
        var body_buffer: [512]u8 = undefined;
        const body = try std.mem.print(&body_buffer, "{s}{s}{s}", .{ literal, chip, next_chip });
        app.composer.set_text(body);
        try app.switch_session("s_other", .created);
        try p.save(io, gpa, &app, f.root);
    }
    var p = try Persistence.open(gpa, io, &f.env, false);
    defer p.close(io);
    {
        const db = p.store.?.db.?;
        var row = try db.prepare("SELECT q.text, i.name, i.data FROM queue q " ++
            "JOIN queue_image i USING (session,pos) WHERE q.session='s_draft' AND q.pos=-1 " ++
            "ORDER BY i.k");
        defer row.finalize();
        try testing.expect(try row.step());
        try testing.expectEqualStrings(expected ++ " ", row.column_text(0));
        try testing.expectEqualStrings("blue.png", row.column_text(1));
        try testing.expectEqualStrings(data, row.column_blob(2));
        try testing.expect(try row.step());
        try testing.expectEqualStrings("orange.jpeg", row.column_text(1));
        try testing.expectEqualStrings(jpeg, row.column_blob(2));
        try testing.expect(!try row.step());
    }
    var app = App.init(gpa);
    defer app.deinit();
    try p.restore(&app, f.root);
    try app.switch_session("s_draft", .existing);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const input = try app.composer.images.payload(scratch.allocator(), app.composer.text());
    try testing.expectEqualStrings(expected, input.text);
    const attachments = input.images orelse return error.TestUnexpectedResult;
    try testing.expectEqual(2, attachments.len);
    try testing.expectEqualStrings("image/png", attachments[0].mime_type);
    try testing.expectEqualStrings(base64, attachments[0].base64);
    try testing.expectEqualStrings("image/jpeg", attachments[1].mime_type);
    try testing.expectEqualStrings("/9j/", attachments[1].base64);
    try testing.expect(std.mem.startsWith(u8, app.composer.text(), literal));

    app.composer.set_text("");
    try p.save(io, gpa, &app, f.root);
    var removed = try p.store.?.db.?.prepare(
        "SELECT data FROM queue_image WHERE session='s_draft' AND pos=-1",
    );
    defer removed.finalize();
    try testing.expect(!try removed.step());
}

// `close` alone writes nothing: the app ends as after a crash.
test "GUI state: the waiting prompts and the draft survive a crash" {
    var f = try Fixture.init();
    defer f.deinit();
    const data = "\x89PNG\r\n\x1a\n" ++ "queued image";
    {
        var p = try Persistence.open(gpa, io, &f.env, false);
        defer p.close(io);
        var app = App.init(gpa);
        defer app.deinit();
        try p.restore(&app, f.root);
        try p.restore_queues(io, &app);
        try app.switch_session("s_open", .created);
        var buffer: [256]u8 = undefined;
        const chip = try app.composer.images.insert(gpa, &buffer, .{
            .data = data,
            .source = "queued.png",
            .text = "",
            .caret = 0,
        });
        const open = try app.queues.get(gpa, "s_open");
        for ([_][]const u8{ "first", chip, "sent before the crash" }) |body| {
            try open.reserve_prompt(gpa, body);
            _ = open.push(body);
        }
        const parked = try app.queues.get(gpa, "s_parked");
        try parked.reserve_prompt(gpa, "parked");
        _ = parked.push("parked");
        // The prompts are saved at once, the draft after the delay.
        app.composer.set_text("half a thought");
        try testing.expectEqual(2_000, p.save_running(io, gpa, &app, true, 1_000));
        app.queues.find("s_open").?.remove(2, .local);
        // The box shows the text of a queued prompt: the draft is still the text of the user.
        try app.composer.stash.ensureTotalCapacity(gpa, app.composer.len);
        app.composer.begin_edit(gpa, .{ .queue = app.queues.find("s_open").?.keys[0] }, "first");
        try testing.expectEqual(1_000, p.save_running(io, gpa, &app, true, 2_000));
        try testing.expectEqual(null, p.save_running(io, gpa, &app, false, 3_000));
        try testing.expectEqual(null, p.save_running(io, gpa, &app, false, 9_000));

        // A second window does not get the prompts that the first one can still send.
        const previous = quiet_warnings();
        defer testing.log_level = previous;
        var second = try Persistence.open(gpa, io, &f.env, false);
        defer second.close(io);
        var other = App.init(gpa);
        defer other.deinit();
        try second.restore_queues(io, &other);
        try testing.expectEqual(0, other.queues.slots.items.len);
        try testing.expectEqual(null, second.save_running(io, gpa, &other, true, 1_000));
    }
    var p = try Persistence.open(gpa, io, &f.env, false);
    defer p.close(io);
    var app = App.init(gpa);
    defer app.deinit();
    try p.restore(&app, f.root);
    try p.restore_queues(io, &app);
    try app.switch_session("s_open", .existing);
    try testing.expectEqualStrings("half a thought", app.composer.text());
    const q = app.queues.find("s_open") orelse return error.NoQueue;
    try testing.expectEqual(2, q.count);
    try testing.expect(q.waits_for_user());
    try testing.expectEqualStrings("first", q.text(0));
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const input = try app.composer.images.payload(scratch.allocator(), q.text(1));
    const images = input.images orelse return error.NoImages;
    try testing.expectEqual(1, images.len);
    try testing.expectEqualStrings("image/png", images[0].mime_type);
    const parked = app.queues.find("s_parked") orelse return error.NoQueue;
    try testing.expectEqualStrings("parked", parked.text(0));

    q.remove(1, .local);
    q.remove(0, .local);
    parked.remove(0, .local);
    _ = p.save_running(io, gpa, &app, true, 1_000);
    for ([_][:0]const u8{
        "SELECT 1 FROM queue WHERE pos >= 0",
        "SELECT 1 FROM queue_image",
        "SELECT 1 FROM kv WHERE key LIKE 'gui:queue-image-marks:%'",
    }) |sql| {
        var left = try p.store.?.db.?.prepare(sql);
        defer left.finalize();
        try testing.expect(!try left.step());
    }
}

test "GUI state Zig decision: interactive uses the server root, not SDL preferences" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.env.put("YMIR_STATE_DIR", "");
    var p = try Persistence.open(gpa, io, &f.env, false);
    defer p.close(io);
    try testing.expect(p.store.?.db != null);
    const db = if (paths.Os.native == .windows) "ymir/ymir.db" else ".ymir/ymir.db";
    _ = try f.tmp.dir.statFile(io, db, .{});
    try f.env.put("YMIR_STATE_DIR", f.root);
    var overridden = try Persistence.open(gpa, io, &f.env, false);
    defer overridden.close(io);
    _ = try f.tmp.dir.statFile(io, "ymir.db", .{});
}

test "GUI state Zig decision: an unresolved root disables saving, not launch" {
    // Windows may resolve the real user's known folders even with an empty environment.
    if (paths.Os.native == .windows) return error.SkipZigTest;
    const previous = quiet_warnings();
    defer testing.log_level = previous;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var p = try Persistence.open(gpa, io, &env, false);
    defer p.close(io);
    try testing.expect(p.store == null);
    try testing.expect(p.root == null);
    try testing.expectEqual((State{}).layout, p.state.layout);
    var app: App = .init(gpa);
    defer app.deinit();
    try p.save(io, gpa, &app, "project");
}

test "GUI state Zig decision: headless ignores the interactive override and removes its private root" {
    var f = try Fixture.init();
    defer f.deinit();
    const private = blk: {
        var p = try Persistence.open(gpa, io, &f.env, true);
        defer p.close(io);
        try testing.expect(p.store.?.db != null);
        try testing.expect(std.mem.eql(u8, std.fs.path.dirname(p.temporary.?).?, f.root));
        try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, "ymir.db", .{}));
        break :blk try gpa.dupe(u8, p.temporary.?);
    };
    defer gpa.free(private);
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, private, .{}));
}

test "GUI state private temp resolver ignores a relative TMPDIR" {
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("TMPDIR", "project");
    const base = try paths.temp_folder(gpa, .linux, &env, .{ .home = "" });
    defer gpa.free(base);
    try testing.expectEqualStrings("/tmp", base);
}

test "GUI state round trip through the kv state entry" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var state: State = .{};
    state.layout.sidebar_w = 414;
    state.layout.chat_width = .wide;
    state.layout.rail_hidden = true;
    {
        var store = try Store.open(io, path);
        defer store.close(io);
        try store.save(io, testing.allocator, &state);
        var row = try store.db.?.prepare("SELECT value,at FROM kv WHERE key='state'");
        defer row.finalize();
        try testing.expect(try row.step());
        const decoded = try storage.schema.decode(arena, row.column_blob(0));
        try testing.expectEqual(@as(f32, 414), decoded.layout.sidebar_w);
        try testing.expect(row.column_int(1) > 0);
    }
    // The database wins even if an obsolete loose file reappears.
    try tmp.dir.writeFile(io, .{ .sub_path = "state.json", .data = "!" });
    var reopened = try Store.open(io, path);
    defer reopened.close(io);
    try testing.expectEqual(state.layout, (try reopened.load(io, arena)).layout);
}

test "GUI state persists word_edit_mode and rejects unknown enum values" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var state: State = .{};
    try testing.expectEqual(.granular, state.settings.word_edit_mode);
    state.settings.word_edit_mode = .default;
    {
        var store = try Store.open(io, path);
        defer store.close(io);
        try store.save(io, testing.allocator, &state);
    }
    {
        var reopened = try Store.open(io, path);
        defer reopened.close(io);
        const loaded = try reopened.load(io, arena);
        try testing.expectEqual(.default, loaded.settings.word_edit_mode);
    }
    // An older state row without word_edit_mode defaults to .granular; unknown values are rejected.
    const older = try storage.schema.decode(arena, "{\"version\":1,\"settings\":{}}");
    try testing.expectEqual(.granular, older.settings.word_edit_mode);
    const bad_mode = "{\"version\":1,\"settings\":{\"word_edit_mode\":\"invalid\"}}";
    try testing.expectError(error.UnknownEnum, storage.schema.decode(arena, bad_mode));
}

test "GUI state imports the loose file before renaming it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const seed = "{\"version\":1,\"layout\":{\"right_w\":430}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "state.json", .data = seed });
    var store = try Store.open(io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    defer store.close(io);
    const state = try store.load(io, arena);
    try testing.expectEqual(@as(f32, 430), state.layout.right_w);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "state.json", .{}));
    const limit: std.Io.Limit = .limited(seed.len + 1);
    const migrated = try tmp.dir.readFileAlloc(io, "state.json.migrated", arena, limit);
    try testing.expectEqualStrings(seed, migrated);
    try testing.expectEqual(state.layout.right_w, (try store.load(io, arena)).layout.right_w);
}

test "GUI state rejects an invalid seed without retiring it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const seed = "{\"version\":1,\"settings\":{\"notify\":\"surprise\"}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "state.json", .data = seed });
    var store = try Store.open(io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    defer store.close(io);
    try testing.expectError(error.UnknownEnum, store.load(io, arena));
    const original = try tmp.dir.readFileAlloc(io, "state.json", arena, .limited(seed.len + 1));
    try testing.expectEqualStrings(seed, original);
    var row = try store.db.?.prepare("SELECT 1 FROM kv WHERE key='state'");
    defer row.finalize();
    try testing.expect(!try row.step());
}

test "GUI state uses a loose file without a database" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    var store: Store = .{ .dir = tmp.dir, .db = null };
    var state: State = .{};
    state.layout.rail_hidden = true;
    try store.save(io, gpa, &state);
    try testing.expect((try store.load(io, memory.allocator())).layout.rail_hidden);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "state.json.migrated", .{}));
}

test "GUI state never uses the loose file beside an unreadable existing database" {
    const previous = quiet_warnings();
    defer testing.log_level = previous;
    var f = try Fixture.init();
    defer f.deinit();
    const dir = f.tmp.dir;
    try dir.writeFile(io, .{ .sub_path = "ymir.db", .data = "not a database" });
    const seed = "{\"version\":1,\"layout\":{\"right_w\":430}}";
    try dir.writeFile(io, .{ .sub_path = "state.json", .data = seed });
    var p = try Persistence.open(gpa, io, &f.env, false);
    defer p.close(io);
    try testing.expect(p.store == null);
    try testing.expectEqual((State{}).layout, p.state.layout);
    var app: App = .init(gpa);
    defer app.deinit();
    try p.save(io, gpa, &app, "project");
    const bytes = try dir.readFileAlloc(io, "state.json", gpa, .limited(seed.len + 1));
    defer gpa.free(bytes);
    try testing.expectEqualStrings(seed, bytes);
}

/// The name, size and content hash of each file in `path`, one per line.
fn listing(path: []const u8, arena: std.mem.Allocator) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    for (names.items) |name| {
        const bytes = try dir.readFileAlloc(io, name, arena, .unlimited);
        try out.writer.print("{s} {d} {x}\n", .{ name, bytes.len, std.hash.Wyhash.hash(0, bytes) });
    }
    return out.written();
}

test "GUI state: the print read changes no file, reads a busy journal's commit, refuses damage" {
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var f = try Fixture.init();
    defer f.deinit();
    var state: State = .{};
    state.settings.start_at = .git_root;
    {
        var store = try Store.open(io, f.root);
        defer store.close(io);
        try store.save(io, gpa, &state);
    }
    const closed = try listing(f.root, arena);
    try testing.expectEqual(.git_root, try storage.start_at(arena, io, &f.env));
    try testing.expectEqualStrings(closed, try listing(f.root, arena));

    // The GUI runs: its journal holds the newer data, which only a side file can read.
    var open = try Store.open(io, f.root);
    state.settings.start_at = .launch;
    try open.save(io, gpa, &state);
    state.settings.start_at = .git_root;
    try open.save(io, gpa, &state);
    // The committed value, not the default.
    try testing.expectEqual(.git_root, try storage.start_at(arena, io, &f.env));
    // Within one process SQLite shares one WAL index per file, so the files of a writer in
    // another process are copies here: the database, its WAL and its WAL index.
    const files = [_][]const u8{ "ymir.db", "ymir.db-wal", "ymir.db-shm" };
    for ([_][]const u8{ "live", "no_index" }, [_]usize{ 3, 2 }) |folder, count| {
        try f.tmp.dir.createDirPath(io, folder);
        for (files[0..count]) |name| {
            const bytes = try f.tmp.dir.readFileAlloc(io, name, arena, .unlimited);
            const target = try std.fs.path.join(arena, &.{ folder, name });
            try f.tmp.dir.writeFile(io, .{ .sub_path = target, .data = bytes });
        }
    }
    open.close(io);
    const live = try std.fs.path.join(arena, &.{ f.root, "live" });
    try f.env.put("YMIR_STATE_DIR", live);
    const busy = try listing(live, arena);
    try testing.expectEqual(.git_root, try storage.start_at(arena, io, &f.env));
    try testing.expectEqualStrings(busy, try listing(live, arena));
    // A journal with no WAL index gives no consistent value, and no file is made.
    const no_index = try std.fs.path.join(arena, &.{ f.root, "no_index" });
    try f.env.put("YMIR_STATE_DIR", no_index);
    const copied = try listing(no_index, arena);
    try testing.expectError(error.PreferenceUnavailable, storage.start_at(arena, io, &f.env));
    try testing.expectEqualStrings(copied, try listing(no_index, arena));
    try f.env.put("YMIR_STATE_DIR", f.root);

    try f.tmp.dir.deleteFile(io, "ymir.db");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "ymir.db", .data = "not a database" });
    try testing.expectError(error.StateUnreadable, storage.start_at(arena, io, &f.env));
}

test "GUI state: the print read finds the preference through a linked state folder" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "real");
    var state: State = .{};
    state.settings.start_at = .git_root;
    {
        var store = try Store.open(io, try std.fs.path.join(arena, &.{ f.root, "real" }));
        defer store.close(io);
        try store.save(io, gpa, &state);
    }
    try f.tmp.dir.symLink(io, "real", "alias", .{ .is_directory = true });
    try f.env.put("YMIR_STATE_DIR", try std.fs.path.join(arena, &.{ f.root, "alias" }));
    try testing.expectEqual(.git_root, try storage.start_at(arena, io, &f.env));
}

test "GUI state launches with defaults and preserves a row with a bad enum on exit" {
    const previous = quiet_warnings();
    defer testing.log_level = previous;
    var f = try Fixture.init();
    defer f.deinit();
    const invalid = "{\"version\":1,\"settings\":{\"notify\":\"surprise\"}}";
    var store = try Store.open(io, f.root);
    defer store.close(io);
    try store.db.?.exec("INSERT INTO kv VALUES('state','" ++ invalid ++ "',0)");
    var p = try Persistence.open(gpa, io, &f.env, false);
    defer p.close(io);
    try testing.expect(p.store == null);
    try testing.expectEqual((State{}).settings.notify, p.state.settings.notify);
    var app: App = .init(gpa);
    defer app.deinit();
    try p.save(io, gpa, &app, "project");
    var row = try store.db.?.prepare("SELECT value FROM kv WHERE key='state'");
    defer row.finalize();
    try testing.expect(try row.step());
    try testing.expectEqualStrings(invalid, row.column_blob(0));
}

test "GUI state keeps a committed import after failed rename and retries retirement" {
    const previous = quiet_warnings();
    defer testing.log_level = previous;
    var f = try Fixture.init();
    defer f.deinit();
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const dir = f.tmp.dir;
    try dir.createDir(io, "state.json.migrated", storage.PRIVATE_DIR);
    const seed = "{\"version\":1,\"layout\":{\"right_w\":430}}";
    try dir.writeFile(io, .{ .sub_path = "state.json", .data = seed });
    var store = try Store.open(io, f.root);
    defer store.close(io);
    try testing.expectEqual(@as(f32, 430), (try store.load(io, arena)).layout.right_w);
    try dir.deleteDir(io, "state.json.migrated");
    try dir.writeFile(io, .{ .sub_path = "state.json", .data = "obsolete" });
    try testing.expectEqual(@as(f32, 430), (try store.load(io, arena)).layout.right_w);
    try testing.expectError(error.FileNotFound, dir.statFile(io, "state.json", .{}));
    _ = try dir.statFile(io, "state.json.migrated", .{});
}

test "GUI state loose read accepts exactly one MiB and rejects one more byte" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const max = storage.schema.MAX_BYTES;
    const bytes = try arena.alloc(u8, max + 1);
    @memset(bytes, ' ');
    const seed = "{\"version\":1,\"layout\":{\"right_w\":430}}";
    @memcpy(bytes[0..seed.len], seed);
    var store: Store = .{ .dir = tmp.dir, .db = null };
    try tmp.dir.writeFile(io, .{ .sub_path = "state.json", .data = bytes[0..max] });
    try testing.expectEqual(@as(f32, 430), (try store.load(io, arena)).layout.right_w);
    try tmp.dir.writeFile(io, .{ .sub_path = "state.json", .data = bytes });
    try testing.expectError(error.StateTooLarge, store.load(io, arena));
}

test "GUI state save failure does not interrupt orderly shutdown reporting" {
    const previous = quiet_warnings();
    defer testing.log_level = previous;
    var f = try Fixture.init();
    defer f.deinit();
    var p = try Persistence.open(gpa, io, &f.env, true);
    defer p.close(io);
    try p.store.?.db.?.exec("DROP TABLE kv");
    var app: App = .init(gpa);
    defer app.deinit();
    try testing.expectError(error.StateWriteFailed, p.save(io, gpa, &app, f.root));
    p.save_on_exit(io, gpa, &app, f.root);
}

// reference: src/gui/app_storage.odin:44 (storage_drop_pastes): Delete keeps the last day's
// pasted texts (i18n.odin:2386) and removes the older ones.
test "settings storage: Delete removes the pasted texts older than a day" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try Persistence.open(gpa, io, &f.env, true);
    defer p.close(io);
    const dir = p.directory().?;
    const pastes = try dir.createDirPathOpen(io, "pastes", .{});
    defer pastes.close(io);
    try pastes.writeFile(io, .{ .sub_path = "old.txt", .data = "old" });
    try pastes.writeFile(io, .{ .sub_path = "new.txt", .data = "new" });
    const now = std.Io.Timestamp.now(io, .real);
    const two_days: std.Io.Timestamp = .{
        .nanoseconds = now.nanoseconds - 2 * std.time.ns_per_day,
    };
    try pastes.setTimestamps(io, "old.txt", .{ .modify_timestamp = .{ .new = two_days } });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try Persistence.drop_pastes(io, arena.allocator(), dir, now);
    try testing.expectError(error.FileNotFound, pastes.statFile(io, "old.txt", .{}));
    _ = try pastes.statFile(io, "new.txt", .{});
}

test "Settings text controls: save a changed profile in the pinned state folder" {
    var f = try Fixture.init();
    defer f.deinit();
    var p = try Persistence.open(gpa, io, &f.env, true);
    defer p.close(io);
    var app: App = .init(gpa);
    defer app.deinit();
    try p.restore_subagents(io, &app);
    const config = &app.subagent_profiles.config;
    const copy = try @import("ymir_app").subagents.profile_copy(config, 0);
    app.subagent_profiles.changed = true;
    p.save_on_exit(io, gpa, &app, f.root);
    try p.restore_subagents(io, &app);
    try testing.expectEqualStrings("Balanced 2", config.profiles.items[copy].name);
}

test "view keep: diff toggles persist per session across restart" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        var p = try Persistence.open(gpa, io, &f.env, false);
        defer p.close(io);
        var app: App = .init(gpa);
        defer app.deinit();
        try p.restore(&app, f.root);
        try app.set_current("sess_a");
        app.diff.wrap = false;
        app.diff.split = true;
        app.diff.whitespace = true;
        app.diff.hide_tests = true;
        app.diff.tree = true;

        try app.set_current("sess_b");
        app.diff.wrap = true;
        app.diff.split = false;
        app.diff.whitespace = false;
        app.diff.hide_tests = false;
        app.diff.tree = false;

        try p.save(io, gpa, &app, f.root);
    }
    var p = try Persistence.open(gpa, io, &f.env, false);
    defer p.close(io);
    var app: App = .init(gpa);
    defer app.deinit();
    try p.restore(&app, f.root);
    try app.set_current("sess_a");
    try testing.expect(!app.diff.wrap);
    try testing.expect(app.diff.split);
    try testing.expect(app.diff.whitespace);
    try testing.expect(app.diff.hide_tests);
    try testing.expect(app.diff.tree);

    try app.set_current("sess_b");
    try testing.expect(app.diff.wrap);
    try testing.expect(!app.diff.split);
    try testing.expect(!app.diff.whitespace);
    try testing.expect(!app.diff.hide_tests);
    try testing.expect(!app.diff.tree);
}
