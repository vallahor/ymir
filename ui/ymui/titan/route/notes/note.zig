//! One note.
const route = @import("../route.zig");
const app = @import("routes.zig").app;
const Services = @import("services.zig");
const titan = @import("../../root.zig");
const Note = @This();
const Cx = app.Cx(Note);

pub const Params = struct { id: Services.NoteId };
pub const Data = struct { text: []const u8 };
pub const Event = union(enum) { renamed };
pub const saved = .{ .draft, .scroll };

draft: Services.NoteText = .{},
scroll: f32 = 0,
menu_open: bool = false,
renames: u32 = 0,

pub fn load(l: Cx.Load) route.LoadError!?Data {
    if (l.begin) l.services.ask_note(l.ticket, l.params.id);
    return .{ .text = try l.services.take_note(l.ticket, l.arena) orelse return null };
}

pub fn receive(note: *Note, r: Cx.Receive) route.LoadError!void {
    switch (r.event) {
        .renamed => note.renames += 1,
    }
}

pub fn draw(note: *Note, cx: *Cx) Cx.Error!void {
    _ = try titan.label(cx.ui, @src(), cx.data.text, .{ .tag = "text" });
    // The page keeps the bytes; the buffer of the field lives for this call only.
    var buffer: titan.TextField.TextBuffer = .init(&note.draft.bytes);
    buffer.len = note.draft.len;
    _ = try titan.TextField.new(.none).tag("draft").value(&buffer).show(cx.ui, @src());
    note.draft.len = @intCast(buffer.len);
    if (try titan.Button.draw(cx.ui, @src(), "Save", .{}))
        cx.services.save(cx.params.id, note.draft);
}
