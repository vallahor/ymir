//! Exercise both production entry points on one private global database.
const std = @import("std");
const server = @import("ymir_server");
const gui = @import("state_store");
const App = @import("ymir_app").App;
const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;
const known_version = server.store.schema.of(.ymir).version;

test "client model override removal keeps the other model and restores the server default" {
    const client = @import("ymir_app");
    const layers = server.settings.layers;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    const Model = @TypeOf(app.palette.model_tools.models[0]);
    try testing.expectEqual(null, Model.parse("bad"));
    const first = Model.parse("p/m") orelse return error.BadFixture;
    const second = Model.parse("a/b") orelse return error.BadFixture;
    var rows = try client.link.edit_model_tools(arena, .null, .{ .model = .{
        .target = first,
        .mode = .all,
    } });
    rows = try client.link.edit_model_tools(arena, rows, .{ .model = .{
        .target = second,
        .mode = .codemode,
    } });
    var stack = layers.empty_stack();
    for ([_]bool{ false, true }) |clear| {
        if (clear) rows = try client.link.edit_model_tools(arena, rows, .{ .model = .{
            .target = first,
            .mode = null,
        } });
        const count: usize = if (clear) 1 else 2;
        try testing.expectEqual(count, rows.object.count());
        try testing.expect(rows.object.contains(second.name()));
        const text = try std.json.Stringify.valueAlloc(arena, rows, .{});
        stack.set(.global, .{ .members = &.{
            .{ .key = "tools_mode", .value = "\"codemode\"" },
            .{ .key = "tools_mode_models", .value = text },
        } });
        const mode = try layers.tools_mode_of(arena, &stack, first.name(), null);
        try testing.expectEqual(if (clear) @TypeOf(mode).codemode else .all, mode);
        const kept = try layers.tools_mode_of(arena, &stack, second.name(), null);
        try testing.expectEqual(.codemode, kept);
    }
    const legacy = "{\"version\":1,\"settings\":{\"ui_scale\":110,\"tools_mode\":\"codemode\"}," ++
        "\"tools_mode_models\":{\"p/m\":\"codemode\"}}";
    var state = try client.state.parse(gpa, legacy, .{});
    defer state.deinit(gpa);
    try testing.expectEqual(110, state.settings.ui_scale);
    const saved = try client.state.marshal(arena, &state);
    try testing.expect(std.mem.find(u8, saved, "tools_mode") == null);
}

test "GUI state creates the server schema on first open" {
    var home = try server.ymir_db.TestHome.init();
    defer home.deinit();
    var state: gui.schema.State = .{};
    state.layout.rail_hidden = true;
    {
        var store = try gui.Store.open(io, home.layout.root);
        defer store.close(io);
        try store.save(io, gpa, &state);
    }
    var db = try home.open_db();
    defer db.close();
    try testing.expectEqual(known_version, try db.user_version());
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const bytes = (try server.ymir_db.kv_get(db, arena, "state")).?;
    try testing.expect((try gui.schema.decode(arena, bytes)).layout.rail_hidden);
    for (server.store.schema.of(.ymir).objects) |object| {
        var stmt = try db.prepare("SELECT sql FROM sqlite_schema WHERE name=?");
        defer stmt.finalize();
        try stmt.bind_text(1, object.name);
        try testing.expect(try stmt.step());
        try testing.expectEqualStrings(object.sql, stmt.column_text(0));
    }
}

test "GUI state updates only its key when the server creates the database first" {
    var home = try server.ymir_db.TestHome.init();
    defer home.deinit();
    {
        var db = try home.open_db();
        defer db.close();
        try server.ymir_db.kv_put(db, "pin", "keep", 10);
        try server.ymir_db.kv_put(db, "state", "{\"version\":1,\"layout\":{\"right_w\":430}}", 1);
    }
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    {
        var store = try gui.Store.open(io, home.layout.root);
        defer store.close(io);
        var state = try store.load(io, arena);
        try testing.expectEqual(@as(f32, 430), state.layout.right_w);
        state.layout.right_w = 456;
        try store.save(io, gpa, &state);
    }
    var db = try home.open_db();
    defer db.close();
    try testing.expectEqual(known_version, try db.user_version());
    try testing.expectEqualStrings("keep", (try server.ymir_db.kv_get(db, arena, "pin")).?);
    const bytes = (try server.ymir_db.kv_get(db, arena, "state")).?;
    try testing.expectEqual(@as(f32, 456), (try gui.schema.decode(arena, bytes)).layout.right_w);
}

test "GUI state commits while a server WAL reader holds a snapshot" {
    var home = try server.ymir_db.TestHome.init();
    defer home.deinit();
    var db = try home.open_db();
    defer db.close();
    var store = try gui.Store.open(io, home.layout.root);
    defer store.close(io);
    for ([_]server.store.Db{ db, store.db.? }) |connection| {
        var journal = try connection.prepare("PRAGMA journal_mode");
        defer journal.finalize();
        try testing.expect(try journal.step());
        try testing.expectEqualStrings("wal", journal.column_text(0));
        var timeout = try connection.prepare("PRAGMA busy_timeout");
        defer timeout.finalize();
        try testing.expect(try timeout.step());
        try testing.expectEqual(server.store.BUSY_TIMEOUT_MS, timeout.column_int(0));
    }
    {
        var reader = try db.prepare("SELECT count(*) FROM kv");
        defer reader.finalize();
        try testing.expect(try reader.step());
        try testing.expectEqual(0, reader.column_int(0));
        try store.save(io, gpa, &.{});
        try testing.expect(try server.ymir_db.kv_get(db, gpa, "state") == null);
    }
    const saved = (try server.ymir_db.kv_get(db, gpa, "state")).?;
    defer gpa.free(saved);
    var integrity = try db.prepare("PRAGMA integrity_check");
    defer integrity.finalize();
    try testing.expect(try integrity.step());
    try testing.expectEqualStrings("ok", integrity.column_text(0));
}

test "GUI state leaves older and newer server databases unchanged" {
    const level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = level;
    // v4 ymir databases migrate forward to v5; v3 is refused as VersionOlder.
    for ([_]u32{ 3, known_version + 1 }) |version| {
        var home = try server.ymir_db.TestHome.init();
        defer home.deinit();
        {
            var db = try home.open_db();
            defer db.close();
            try server.ymir_db.kv_put(db, "state", "{\"version\":1}", 0);
            try db.set_user_version(version);
        }
        const path = try home.layout.file(gpa, .native, server.ymir_db.FILE_NAME);
        defer gpa.free(path);
        const dir = std.Io.Dir.cwd();
        const before = try dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(before);
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        try env.put("YMIR_STATE_DIR", home.layout.root);
        var p = try gui.Persistence.open(gpa, io, &env, false);
        defer p.close(io);
        try testing.expect(p.store == null);
        var app: App = .init(gpa);
        defer app.deinit();
        try p.restore(&app, home.home);
        try testing.expectEqualStrings(
            "Storage unavailable; state not saved.",
            app.composer.notice(),
        );
        try p.save(io, gpa, &app, home.home);
        const after = try dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualSlices(u8, before, after);
    }
}
