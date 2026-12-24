//! Composer attachments and waiting prompts in ymir.db, separate from the text-only state.
const std = @import("std");
const screens = @import("ymir_app");
const state_db = @import("state_db");
const Allocator = std.mem.Allocator;
const App = screens.App;
const Images = @FieldType(screens.composer.Composer, "images");
const TEXT_BYTES_MAX = screens.composer.TEXT_BYTES_MAX;
/// The queue position of the draft. A waiting prompt has its place in the queue instead.
pub const DRAFT_POS = -1;
/// The most bytes of a waiting prompt, or of the prompts that go back to a draft together.
const WAITING_BYTES_MAX = 4 << 20;

inline fn marks_key(comptime pos: []const u8) []const u8 {
    return "CASE " ++ pos ++ " WHEN -1 THEN 'gui:draft-image-marks:' " ++
        "ELSE 'gui:queue-image-marks:' || " ++ pos ++ " || ':' END || ?1";
}

pub const StoreError = state_db.SqlError || Images.PayloadError;
pub const ReadError = state_db.SqlError || Images.Error;

pub fn save(
    db: state_db.Db,
    arena: Allocator,
    app: *const App,
    key: []const u8,
    pos: i64,
    text: []const u8,
    now: i64,
) StoreError!void {
    try clear(db, key, pos);
    const packed_text = app.composer.images.pack_draft(arena, text) catch |err| blk: {
        // The text of a waiting prompt is in no other place: it stays without its images.
        if (pos == DRAFT_POS or err == error.OutOfMemory) return err;
        std.log.warn("Images of a waiting prompt not saved: {t}", .{err});
        break :blk null;
    };
    if (packed_text == null and pos == DRAFT_POS) return;
    var row = try db.prepare("INSERT INTO queue (session,pos,text,at) VALUES (?,?,?,?)");
    defer row.finalize();
    try row.bind_text(1, key);
    try row.bind_int(2, pos);
    try row.bind_text(3, if (packed_text) |found| found.text else text);
    try row.bind_int(4, now);
    _ = try row.step();
    const saved = packed_text orelse return;

    // Keep the queue text and image rows readable by older clients.
    var marks = try db.prepare("INSERT INTO kv (key,value,at) VALUES (" ++
        marks_key("?4") ++ ",?2,?3)");
    defer marks.finalize();
    try marks.bind_text(1, key);
    try marks.bind_blob(2, saved.marks.?);
    try marks.bind_int(3, now);
    try marks.bind_int(4, pos);
    _ = try marks.step();

    var blob = try db.prepare(
        "INSERT INTO queue_image (session,pos,k,name,data) VALUES (?,?,?,?,?)",
    );
    defer blob.finalize();
    for (saved.attachments, 0..) |attachment, index| {
        try blob.bind_text(1, key);
        try blob.bind_int(2, pos);
        try blob.bind_int(3, @intCast(index));
        try blob.bind_text(4, attachment.name);
        try blob.bind_blob(5, attachment.data);
        _ = try blob.step();
        blob.reset();
    }
}

pub fn clear(db: state_db.Db, key: []const u8, pos: i64) state_db.SqlError!void {
    var row = try db.prepare("DELETE FROM queue WHERE session=? AND pos=?");
    defer row.finalize();
    try row.bind_text(1, key);
    try row.bind_int(2, pos);
    _ = try row.step();
    var blob = try db.prepare("DELETE FROM queue_image WHERE session=? AND pos=?");
    defer blob.finalize();
    try blob.bind_text(1, key);
    try blob.bind_int(2, pos);
    _ = try blob.step();
    var marks = try db.prepare("DELETE FROM kv WHERE key = " ++ marks_key("?2"));
    defer marks.finalize();
    try marks.bind_text(1, key);
    try marks.bind_int(2, pos);
    _ = try marks.step();
}

/// Drops every row of the session but its draft.
pub fn clear_rows(db: state_db.Db, key: []const u8) state_db.SqlError!void {
    for ([_][]const u8{
        "DELETE FROM kv WHERE key IN (SELECT " ++ marks_key("pos") ++
            " FROM queue WHERE session=?1 AND pos<>-1)",
        "DELETE FROM queue_image WHERE session=?1 AND pos<>-1",
        "DELETE FROM queue WHERE session=?1 AND pos<>-1",
    }) |sql| {
        var statement = try db.prepare(sql);
        defer statement.finalize();
        try statement.bind_text(1, key);
        _ = try statement.step();
    }
}

pub fn load(
    db: state_db.Db,
    arena: Allocator,
    app: *App,
    key: []const u8,
    pos: i64,
) ReadError!?[]const u8 {
    const text_max: u32 = if (pos == DRAFT_POS) TEXT_BYTES_MAX else WAITING_BYTES_MAX;
    var row = try db.prepare("SELECT octet_length(text), CASE WHEN octet_length(text) <= ? " ++
        "THEN text END FROM queue WHERE session=? AND pos=?");
    defer row.finalize();
    try row.bind_int(1, text_max);
    try row.bind_text(2, key);
    try row.bind_int(3, pos);
    if (!try row.step()) return null;
    if (row.column_int(0) > text_max) return error.TooLarge;

    var blobs = try db.prepare("SELECT k, name, length(data), CASE WHEN length(data) <= ? " ++
        "THEN data END FROM queue_image WHERE session=? AND pos=? ORDER BY k LIMIT ?");
    defer blobs.finalize();
    try blobs.bind_int(1, Images.PROMPT_BYTES_MAX);
    try blobs.bind_text(2, key);
    try blobs.bind_int(3, pos);
    try blobs.bind_int(4, Images.COUNT_MAX + 1);
    var attachments: [Images.COUNT_MAX]Images.Named = undefined;
    var count: u32 = 0;
    var remaining: i64 = Images.PROMPT_BYTES_MAX;
    for (0..Images.COUNT_MAX + 1) |index| {
        if (!try blobs.step()) break;
        if (index == Images.COUNT_MAX) return error.TooMany;
        if (blobs.column_int(0) != index) return error.Unreadable;
        const size = blobs.column_int(2);
        if (size <= 0 or size > remaining) return error.TooLarge;
        const name = screens.markdown.clip_utf8(blobs.column_text(1), 256);
        attachments[index] = .{
            .data = try arena.dupe(u8, blobs.column_blob(3)),
            .name = try arena.dupe(u8, name),
        };
        count += 1;
        remaining -= size;
    }
    const body = row.column_text(1);
    // The state holds the text of a draft with no image.
    if (count == 0) return if (pos == DRAFT_POS) null else try arena.dupe(u8, body);
    var marks = try db.prepare("SELECT length(value), CASE WHEN length(value) = ?2 " ++
        "THEN value END FROM kv WHERE key = " ++ marks_key("?3"));
    defer marks.finalize();
    try marks.bind_text(1, key);
    const mark_bytes: i64 = @intCast(@divCeil(body.len, 8));
    try marks.bind_int(2, mark_bytes);
    try marks.bind_int(3, pos);
    const bits = if (try marks.step()) blk: {
        if (marks.column_int(0) != mark_bytes) return error.Unreadable;
        break :blk marks.column_blob(1);
    } else null;
    const saved: Images.SavedDraft = .{
        .text = body,
        .attachments = attachments[0..count],
        .marks = bits,
    };
    return try app.composer.images.unpack_draft(app.gpa, arena, saved, text_max);
}
