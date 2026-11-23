//! Composer attachments in ymir.db, separate from the text-only state.
const std = @import("std");
const screens = @import("ymir_app");
const state_db = @import("state_db");
const Allocator = std.mem.Allocator;
const App = screens.App;
const Images = @FieldType(screens.composer.Composer, "images");
const TEXT_BYTES_MAX = screens.composer.TEXT_BYTES_MAX;
const POSITION = -1;
const MARKS_KEY = "'gui:draft-image-marks:' || ?1";

pub const StoreError = state_db.SqlError || Images.PayloadError;
pub const ReadError = state_db.SqlError || Images.Error;

pub fn save(
    db: state_db.Db,
    arena: Allocator,
    app: *const App,
    key: []const u8,
    text: []const u8,
    now: i64,
) StoreError!void {
    try clear(db, key);
    const saved = (try app.composer.images.pack_draft(arena, text)) orelse return;
    var row = try db.prepare("INSERT INTO queue (session,pos,text,at) VALUES (?,?,?,?)");
    defer row.finalize();
    try row.bind_text(1, key);
    try row.bind_int(2, POSITION);
    try row.bind_text(3, saved.text);
    try row.bind_int(4, now);
    _ = try row.step();

    // Keep the queue text and image rows readable by older clients.
    var marks = try db.prepare("INSERT INTO kv (key,value,at) VALUES (" ++
        MARKS_KEY ++ ",?2,?3)");
    defer marks.finalize();
    try marks.bind_text(1, key);
    try marks.bind_blob(2, saved.marks.?);
    try marks.bind_int(3, now);
    _ = try marks.step();

    var blob = try db.prepare(
        "INSERT INTO queue_image (session,pos,k,name,data) VALUES (?,?,?,?,?)",
    );
    defer blob.finalize();
    for (saved.attachments, 0..) |attachment, index| {
        try blob.bind_text(1, key);
        try blob.bind_int(2, POSITION);
        try blob.bind_int(3, @intCast(index));
        try blob.bind_text(4, attachment.name);
        try blob.bind_blob(5, attachment.data);
        _ = try blob.step();
        blob.reset();
    }
}

pub fn clear(db: state_db.Db, key: []const u8) state_db.SqlError!void {
    var row = try db.prepare("DELETE FROM queue WHERE session=? AND pos=?");
    defer row.finalize();
    try row.bind_text(1, key);
    try row.bind_int(2, POSITION);
    _ = try row.step();
    var blob = try db.prepare("DELETE FROM queue_image WHERE session=? AND pos=?");
    defer blob.finalize();
    try blob.bind_text(1, key);
    try blob.bind_int(2, POSITION);
    _ = try blob.step();
    var marks = try db.prepare("DELETE FROM kv WHERE key = " ++ MARKS_KEY);
    defer marks.finalize();
    try marks.bind_text(1, key);
    _ = try marks.step();
}

pub fn load(
    db: state_db.Db,
    arena: Allocator,
    app: *App,
    key: []const u8,
) ReadError!?[]const u8 {
    var row = try db.prepare("SELECT octet_length(text), CASE WHEN octet_length(text) <= ? " ++
        "THEN text END FROM queue WHERE session=? AND pos=?");
    defer row.finalize();
    try row.bind_int(1, TEXT_BYTES_MAX);
    try row.bind_text(2, key);
    try row.bind_int(3, POSITION);
    if (!try row.step()) return null;
    if (row.column_int(0) > TEXT_BYTES_MAX) return error.TooLarge;

    var blobs = try db.prepare("SELECT k, name, length(data), CASE WHEN length(data) <= ? " ++
        "THEN data END FROM queue_image WHERE session=? AND pos=? ORDER BY k LIMIT ?");
    defer blobs.finalize();
    try blobs.bind_int(1, Images.PROMPT_BYTES_MAX);
    try blobs.bind_text(2, key);
    try blobs.bind_int(3, POSITION);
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
    if (count == 0) return null;
    const body = row.column_text(1);
    var marks = try db.prepare("SELECT length(value), CASE WHEN length(value) = ?2 " ++
        "THEN value END FROM kv WHERE key = " ++ MARKS_KEY);
    defer marks.finalize();
    try marks.bind_text(1, key);
    const mark_bytes: i64 = @intCast(@divCeil(body.len, 8));
    try marks.bind_int(2, mark_bytes);
    const bits = if (try marks.step()) blk: {
        if (marks.column_int(0) != mark_bytes) return error.Unreadable;
        break :blk marks.column_blob(1);
    } else null;
    const saved: Images.SavedDraft = .{
        .text = body,
        .attachments = attachments[0..count],
        .marks = bits,
    };
    return try app.composer.images.unpack_draft(app.gpa, arena, saved, TEXT_BYTES_MAX);
}
