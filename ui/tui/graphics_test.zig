//! Frames with images: the cell grid of each protocol, and the bytes that go to the terminal.

const std = @import("std");
const builtin = @import("builtin");
const image_shrink = @import("image_shrink");
const ymir_client = @import("ymir_client");

const App = @import("app.zig");
const Screen = @import("screen.zig");
const cells = @import("cells.zig");
const clipboard_image = @import("clipboard_image.zig");
const event = @import("event.zig");
const graphics = @import("graphics.zig");
const input = @import("input.zig");
const tty = @import("tty.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;
const Client = ymir_client.client.Client;
const prompt_image = ymir_client.prompt_image;

pub const PngError = Allocator.Error || std.Io.Writer.Error;

/// A gray PNG of `w` by `h` pixels, not compressed. `shade` makes one image differ from another.
pub fn png(arena: Allocator, w: u32, h: u32, shade: u8) PngError![]const u8 {
    const raw = try arena.alloc(u8, (w + 1) * h);
    @memset(raw, shade);
    for (0..h) |row| raw[row * (w + 1)] = 0;
    var data: std.Io.Writer.Allocating = .init(arena);
    const deflate = &data.writer;
    try deflate.writeAll(&.{ 0x78, 0x01 });
    const BLOCK_BYTES_MAX = 65_535;
    var at: usize = 0;
    while (at < raw.len) {
        const size: u16 = @intCast(@min(raw.len - at, BLOCK_BYTES_MAX));
        try deflate.writeByte(@intFromBool(at + size == raw.len));
        try deflate.writeInt(u16, size, .little);
        try deflate.writeInt(u16, ~size, .little);
        try deflate.writeAll(raw[at..][0..size]);
        at += size;
    }
    try deflate.writeInt(u32, std.hash.Adler32.hash(raw), .big);
    var header: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 0 };
    std.mem.writeInt(u32, header[0..4], w, .big);
    std.mem.writeInt(u32, header[4..8], h, .big);
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("\x89PNG\r\n\x1a\n");
    try write_chunk(&out.writer, "IHDR", &header);
    try write_chunk(&out.writer, "IDAT", data.written());
    try write_chunk(&out.writer, "IEND", "");
    return out.written();
}

fn write_chunk(out: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(kind);
    try out.writeAll(data);
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(data);
    try out.writeInt(u32, crc.final(), .big);
}

pub fn base64_of(arena: Allocator, data: []const u8) Allocator.Error![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(data.len)), data);
}

/// An app, its screen and a file that takes the bytes for the terminal.
const Rig = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    dir: []const u8,
    sink: std.Io.File,
    sink_read: u64 = 0,
    app: App,
    client: Client,
    screen: Screen = .{},
    front: cells.Buffer,
    back: cells.Buffer,
    clear: bool = true,
    awake_ms: i64 = 10_000,

    fn init(rig: *Rig, cols: u16, rows: u16, protocol: graphics.Protocol) !void {
        const gpa = testing.allocator;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const sink = try tmp.dir.createFile(testing.io, "terminal.bin", .{ .read = true });
        errdefer sink.close(testing.io);
        rig.* = .{
            .arena_state = .init(gpa),
            .tmp = tmp,
            .dir = "",
            .sink = sink,
            .app = undefined,
            .client = undefined,
            .front = undefined,
            .back = undefined,
        };
        errdefer rig.arena_state.deinit();
        const arena = rig.arena_state.allocator();
        rig.dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        rig.front = try .init(gpa, cols, rows);
        errdefer rig.front.deinit(gpa);
        rig.back = try .init(gpa, cols, rows);
        errdefer rig.back.deinit(gpa);
        rig.client = try .init(gpa, testing.io, .{});
        errdefer comptime unreachable;
        rig.app = .init(gpa, .{ .root = "/proj", .cwd = rig.dir }, rig.dir, "/home/u");
        rig.screen.images.io = testing.io;
        rig.screen.images.protocol = protocol;
        rig.screen.images.cell = .{ .w = 8, .h = 16 };
    }

    fn deinit(rig: *Rig) void {
        const gpa = testing.allocator;
        rig.screen.deinit(gpa);
        rig.app.deinit();
        rig.client.deinit();
        rig.back.deinit(gpa);
        rig.front.deinit(gpa);
        rig.arena_state.deinit();
        rig.sink.close(testing.io);
        rig.tmp.cleanup();
    }

    /// The bytes of the next frame.
    fn frame(rig: *Rig) ![]const u8 {
        const arena = rig.arena_state.allocator();
        var terminal: tty.Tty = .{ .fd = rig.sink.handle };
        rig.awake_ms += 50;
        try rig.screen.draw(
            arena,
            &terminal,
            &rig.app,
            &rig.front,
            &rig.back,
            rig.clear,
            .grapheme_cluster,
            .truecolor,
            1_765_000_000,
            rig.awake_ms,
        );
        rig.clear = false;
        const size = try rig.sink.length(testing.io);
        const bytes = try arena.alloc(u8, @intCast(size - rig.sink_read));
        const count = try rig.sink.readPositionalAll(testing.io, bytes, rig.sink_read);
        rig.sink_read = size;
        return bytes[0..count];
    }

    fn resize(rig: *Rig, cols: u16, rows: u16) !void {
        try rig.front.resize(testing.allocator, cols, rows);
        try rig.back.resize(testing.allocator, cols, rows);
        rig.clear = true;
    }

    fn key(rig: *Rig, data: event.Key) !void {
        var events: event.EventList = .empty;
        defer events.deinit(testing.allocator);
        const arena = rig.arena_state.allocator();
        _ = try rig.app.input(&rig.client, arena, .{ .key = data }, &events, .last);
    }

    fn paste(rig: *Rig, text: []const u8) !void {
        var events: event.EventList = .empty;
        defer events.deinit(testing.allocator);
        const span = try events.append_text(testing.allocator, text);
        const arena = rig.arena_state.allocator();
        const data: event.Data = .{ .paste = .{ .text = span } };
        _ = try rig.app.input(&rig.client, arena, data, &events, .last);
    }

    fn write_file(rig: *Rig, name: []const u8, data: []const u8) ![]const u8 {
        try rig.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        return std.fs.path.join(rig.arena_state.allocator(), &.{ rig.dir, name });
    }

    /// The rows `first` to `last` of the screen, with no spaces at their ends.
    fn grid(rig: *Rig, first: u16, last: u16) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(rig.arena_state.allocator());
        for (first..last + 1) |y| {
            var row: std.Io.Writer.Allocating = .init(rig.arena_state.allocator());
            for (0..rig.front.cols) |x| {
                const cell = rig.front.cell(@intCast(x), @intCast(y));
                if (cell.width == 0) continue;
                var scratch: [4]u8 = undefined;
                const text = rig.front.text_bytes(cell.text, &scratch);
                try row.writer.writeAll(if (text.len == 0) " " else text);
            }
            try out.writer.print("{s}\n", .{std.mem.trimEnd(u8, row.written(), " ")});
        }
        return out.written();
    }

    fn load(rig: *Rig, items: []const u8) !void {
        const arena = rig.arena_state.allocator();
        const Item = ymir_client.wire.Item;
        const list = try std.json.parseFromSliceLeaky([]const Item, arena, items, .{});
        try rig.app.timeline.load(arena, .{
            .snapshot_seq = 1,
            .session = .{ .id = "s_img", .title = "Images", .status = .idle, .last_seq = 1 },
            .items = list,
        });
    }

    /// A chat with an image in the user message.
    fn load_prompt(rig: *Rig, name: []const u8, data: []const u8) !void {
        const arena = rig.arena_state.allocator();
        try rig.load(try arena.print("[{{\"id\":\"u1\",\"kind\":\"user_message\"," ++
            "\"status\":\"completed\",\"data\":{{\"text\":\"What is this?\",\"images\":[" ++
            "{{\"mime_type\":\"image/png\",\"base64\":\"{s}\",\"name\":\"{s}\"}}]}}}}," ++
            "{{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"A gray box.\"}}}}]", .{ try base64_of(arena, data), name }));
    }
};

test "tui images: no protocol shows name, type and size; a name cannot send a control byte" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_][2]u16{ .{ 80, 24 }, .{ 140, 40 } }) |size| {
        var rig: Rig = undefined;
        try rig.init(size[0], size[1], .none);
        defer rig.deinit();
        const arena = rig.arena_state.allocator();
        const image = try png(arena, 320, 160, 0x80);
        _ = try rig.write_file("shot.png", image);
        const items = try arena.print("[{{\"id\":\"u1\",\"kind\":\"user_message\"," ++
            "\"status\":\"completed\",\"data\":{{\"text\":\"\",\"images\":[" ++
            "{{\"mime_type\":\"image/png\",\"base64\":\"{s}\"," ++
            "\"name\":\"a\\u001b]0;x\\u0007.png\"}}]}}}}," ++
            "{{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":" ++
            "{{\"tool\":\"read\",\"args\":{{\"path\":\"shot.png\"}},\"output\":\"ok\"}}}}]", .{
            try base64_of(arena, image),
        });
        try rig.load(items);
        const bytes = try rig.frame();
        try testing.expectEqual(null, std.mem.find(u8, bytes, "\x1b]0;x"));
        try testing.expectEqual(null, std.mem.find(u8, bytes, "\x1b_G"));
        try testing.expectEqualStrings(
            \\  [Image #1] a_]0;x_.png · PNG · 320×160
            \\
            \\✓ read shot.png
            \\  ok
            \\  shot.png · PNG · 320×160
            \\
            \\
        , try rig.grid(0, 5));
    }
}
/// The graphics commands in `bytes`, one per line, with the cursor move before each and with
/// the length of the pixels in place of the pixels.
fn commands(arena: Allocator, bytes: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var at: usize = 0;
    while (std.mem.findPos(u8, bytes, at, "\x1b")) |start| {
        const rest = bytes[start + 1 ..];
        const kitty = std.mem.startsWith(u8, rest, "_G");
        const iterm2 = std.mem.startsWith(u8, rest, "]1337;File=");
        at = start + 1;
        if (!kitty and !iterm2) continue;
        const end = std.mem.find(u8, rest, if (kitty) "\x1b\\" else "\x07") orelse
            return error.NoEnd;
        const text = rest[0..end];
        if (start > 0 and bytes[start - 1] == 'H') {
            const move = std.mem.findLast(u8, bytes[0..start], "\x1b[") orelse
                return error.NoMove;
            try out.writer.print("{s} ", .{bytes[move + 2 .. start]});
        }
        const split = std.mem.findScalarLast(u8, text, if (kitty) ';' else ':');
        try out.writer.writeAll(if (split) |index| text[0..index] else text);
        if (split) |index| try out.writer.print(" +{d}", .{text.len - index - 1});
        try out.writer.writeByte('\n');
        at = start + 1 + end;
    }
    return out.written();
}

test "tui images: kitty takes the pixels once, and each move, cut or change deletes the old one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(80, 24, .kitty);
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const image = try png(arena, 320, 128, 0x80);
    try rig.load_prompt("shot.png", image);

    const first = try rig.frame();
    const small = (try image_shrink.thumbnail(gpa, image, graphics.THUMB_SIDE_MAX)).?;
    defer gpa.free(small);
    const sent = try arena.print("\x1b_Ga=t,f=100,t=d,i=1498218496,q=2,m=0;{s}\x1b\\", .{
        try base64_of(arena, small),
    });
    try testing.expectEqual(1, std.mem.count(u8, first, sent));
    try testing.expectEqualStrings(
        \\_Ga=d,d=a,q=2
        \\_Ga=t,f=100,t=d,i=1498218496,q=2,m=0 +2360
        \\3;3H _Ga=p,i=1498218496,p=1,c=40,r=8,C=1,q=2
        \\
    , try commands(arena, first));
    try testing.expectEqualStrings(
        \\▎ What is this?
        \\  [Image #1] shot.png · PNG · 320×128
        \\
        \\
        \\
        \\
        \\
        \\
        \\
        \\
        \\
        \\  A gray box.
        \\
    , try rig.grid(0, 11));

    // The same frame, and a frame with a new letter, send no image.
    try testing.expectEqualStrings("", try commands(arena, try rig.frame()));
    rig.app.help_overlay.show();
    try testing.expectEqualStrings(
        \\_Ga=d,d=i,i=1498218496,p=1,q=2
        \\
    , try commands(arena, try rig.frame()));
    try rig.key(.{ .code = .escape });
    try testing.expectEqualStrings(
        \\3;3H _Ga=p,i=1498218496,p=2,c=40,r=8,C=1,q=2
        \\
    , try commands(arena, try rig.frame()));
    try rig.resize(80, 16);
    try testing.expectEqualStrings(
        \\_Ga=d,d=a,q=2
        \\1;3H _Ga=p,i=1498218496,p=3,c=40,r=7,C=1,q=2,x=0,y=16,w=320,h=112
        \\
    , try commands(arena, try rig.frame()));
    try testing.expectEqualStrings(
        \\
        \\
        \\
        \\
        \\
        \\
        \\
        \\
        \\  A gray box.
        \\
        \\
    , try rig.grid(0, 9));
    try rig.key(.{ .code = .page_up });
    try testing.expectEqualStrings(
        \\_Ga=d,d=i,i=1498218496,p=3,q=2
        \\3;3H _Ga=p,i=1498218496,p=4,c=40,r=7,C=1,q=2,x=0,y=0,w=320,h=112
        \\
    , try commands(arena, try rig.frame()));
    rig.app.session_serial += 1;
    try rig.load("[]");
    try testing.expectEqualStrings(
        \\_Ga=d,d=i,i=1498218496,p=4,q=2
        \\_Ga=d,d=I,i=1498218496,q=2
        \\
    , try commands(arena, try rig.frame()));
    try testing.expectEqualStrings("", try commands(arena, try rig.frame()));
}

test "tui images: iTerm2 gets a whole image, and the cells of a removed one are erased" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(80, 24, .iterm2);
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const image = try png(arena, 320, 128, 0x80);
    try rig.load_prompt("shot.png", image);

    const first = try rig.frame();
    const small = (try image_shrink.thumbnail(gpa, image, graphics.THUMB_SIDE_MAX)).?;
    defer gpa.free(small);
    const sent = try arena.print(":{s}\x07", .{try base64_of(arena, small)});

    try testing.expectEqual(1, std.mem.count(u8, first, sent));
    const WHOLE = "3;3H ]1337;File=inline=1;size=1769;width=40;height=8;" ++
        "preserveAspectRatio=0;doNotMoveCursor=1 +2360\n";
    try testing.expectEqualStrings(WHOLE, try commands(arena, first));
    try testing.expectEqualStrings("", try commands(arena, try rig.frame()));
    rig.app.help_overlay.show();
    const covered = try rig.frame();
    try testing.expectEqualStrings("", try commands(arena, covered));
    try testing.expectEqual(8, std.mem.count(u8, covered, "\x1b[40X"));
    try rig.key(.{ .code = .escape });
    try testing.expectEqualStrings(WHOLE, try commands(arena, try rig.frame()));
    // The window cuts the image: it is not drawn, and the resize erased the screen.
    try rig.resize(80, 16);
    try testing.expectEqualStrings("", try commands(arena, try rig.frame()));
    try rig.resize(80, 24);
    _ = try rig.frame();
    rig.app.session_serial += 1;
    try rig.load("[]");
    const other = try rig.frame();
    try testing.expectEqualStrings("", try commands(arena, other));
    try testing.expectEqual(8, std.mem.count(u8, other, "\x1b[40X"));
}

test "tui images: the composer takes pasted paths and the clipboard, and shows each image" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_][2]u16{ .{ 80, 24 }, .{ 140, 40 } }) |size| {
        var rig: Rig = undefined;
        try rig.init(size[0], size[1], .none);
        defer rig.deinit();
        const arena = rig.arena_state.allocator();
        const spaced = try rig.write_file("my shot (1).png", try png(arena, 320, 160, 0x80));
        _ = try rig.write_file("b.png", try png(arena, 16, 16, 0x10));

        // A terminal escapes a dropped path; a copied path has its spaces as they are.
        const escaped = try arena.print("{s}/my\\ shot\\ \\(1\\).png ", .{rig.dir});
        try rig.paste(escaped);
        try rig.paste(spaced);
        try rig.paste(try arena.print("'{s}/b.png'", .{rig.dir}));
        rig.app.clipboard = .{ .fixed = .{ .image = try png(arena, 64, 32, 0x20) } };
        try rig.key(.{ .code = .codepoint, .codepoint = 'v', .mods = .{ .ctrl = true } });
        try testing.expectEqual(4, rig.app.attachments.count);
        try testing.expectEqual(0, rig.app.editor.len);
        _ = try rig.frame();
        const hint = if (size[0] > 80) " · Backspace at the start: remove" else "";
        const all =
            \\  [Image #1] my shot (1).png · PNG · 320×160 · 51 KB
            \\  [Image #2] my shot (1).png · PNG · 320×160 · 51 KB
            \\  [Image #3] b.png · PNG · 16×16 · 1 KB
            \\  [Image #4] clipboard image · PNG · 64×32 · 3 KB{s}
            \\ > Ask anything… (/ for commands)
            \\
        ;
        const expected = try arena.print(all, .{hint});
        try testing.expectEqualStrings(expected, try rig.grid(size[1] - 9, size[1] - 5));

        // Backspace takes the last image away.
        try rig.key(.{ .code = .backspace });
        try rig.key(.{ .code = .backspace });
        try testing.expectEqual(2, rig.app.attachments.count);
        _ = try rig.frame();
        const two =
            \\  [Image #1] my shot (1).png · PNG · 320×160 · 51 KB
            \\  [Image #2] my shot (1).png · PNG · 320×160 · 51 KB{s}
            \\ > Ask anything… (/ for commands)
            \\
        ;
        const less = try arena.print(two, .{hint});
        try testing.expectEqualStrings(less, try rig.grid(size[1] - 7, size[1] - 5));
    }
}

test "tui images: an image that the prompt cannot take gives a notice and no silent loss" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(80, 24, .none);
    defer rig.deinit();
    const arena = rig.arena_state.allocator();

    const text = try rig.write_file("text.png", "not an image");
    try rig.paste(text);
    try testing.expectEqualStrings("The file is not a supported image", rig.app.notice());
    rig.app.clipboard = .{ .fixed = .empty };
    try rig.paste("");
    try testing.expectEqualStrings("The clipboard has no image", rig.app.notice());
    rig.app.clipboard = .{ .fixed = .{ .unavailable = "Install wl-paste or xclip" } };
    try rig.paste("");
    try testing.expectEqualStrings("Install wl-paste or xclip", rig.app.notice());
    try testing.expectEqual(0, rig.app.attachments.count);

    const good = try rig.write_file("b.png", try png(arena, 16, 16, 0x10));
    for (0..prompt_image.COUNT_MAX) |_| try rig.paste(good);
    try rig.paste(good);
    try testing.expectEqual(prompt_image.COUNT_MAX, rig.app.attachments.count);
    try testing.expectEqualStrings("at most 8 images per message", rig.app.notice());
    try testing.expectEqual(0, rig.app.editor.len);

    // A path with no file is text, and the notice says that the file is not there.
    try rig.paste("/no/such/file.png");
    try testing.expectEqualStrings("/no/such/file.png", rig.app.editor.text());
    try testing.expectEqualStrings("cannot read file.png", rig.app.notice());
}

test "tui images: the terminal says which protocol it has, also in a late answer" {
    var parser: input.Parser = .init();
    defer parser.deinit(testing.allocator);
    var events: event.EventList = .empty;
    defer events.deinit(testing.allocator);
    const Case = struct { bytes: []const u8, protocol: graphics.Protocol };
    for ([_]Case{
        .{ .bytes = "\x1b_Gi=31;OK\x1b\\\x1bP>|ghostty 1.2.0\x1b\\", .protocol = .kitty },
        .{ .bytes = "\x1b_Gi=31;OK\x1b\\\x1bP>|kitty(0.42.0)\x1b\\", .protocol = .kitty },
        .{ .bytes = "\x1bP>|iTerm2 3.5.10\x1b\\", .protocol = .iterm2 },
        .{ .bytes = "\x1b_Gi=31;ENOTSUPPORTED\x1b\\", .protocol = .none },
        .{ .bytes = "\x1b_Gi=9;OK\x1b\\", .protocol = .none },
        .{ .bytes = "\x1bP>|tmux 3.5a\x1b\\", .protocol = .none },
        .{ .bytes = "\x1b[?62;22c", .protocol = .none },
    }) |case| {
        try parser.feed(testing.allocator, case.bytes, 0, &events);
        var report: @import("renderer.zig").ProbeReport = .{};
        for (parser.take_replies()) |reply| report.add(reply);
        const protocol = graphics.protocol_of(report.kitty_graphics, report.terminal);
        try testing.expectEqual(case.protocol, protocol);
        // The same answer, one byte in each read.
        var split: @import("renderer.zig").ProbeReport = .{};
        for (case.bytes) |byte| {
            try parser.feed(testing.allocator, &.{byte}, 0, &events);
            for (parser.take_replies()) |reply| split.add(reply);
        }
        try testing.expectEqual(
            case.protocol,
            graphics.protocol_of(split.kitty_graphics, split.terminal),
        );
        try testing.expectEqual(0, events.events.items.len);
    }
}
test "tui images: the result of a read draws the file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(80, 24, .kitty);
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const image = try png(arena, 320, 128, 0x80);
    _ = try rig.write_file("shot.png", image);
    try rig.load("[{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":" ++
        "{\"tool\":\"read\",\"args\":{\"path\":\"shot.png\"},\"output\":\"ok\"}}]");
    const first = try rig.frame();
    const small = (try image_shrink.thumbnail(gpa, image, graphics.THUMB_SIDE_MAX)).?;
    defer gpa.free(small);
    try testing.expect(std.mem.find(u8, first, try base64_of(arena, small)) != null);
    try testing.expectEqualStrings(
        \\_Ga=d,d=a,q=2
        \\_Ga=t,f=100,t=d,i=1498218496,q=2,m=0 +2360
        \\4;3H _Ga=p,i=1498218496,p=1,c=40,r=8,C=1,q=2
        \\
    , try commands(arena, first));
}

test "tui images: a broken UTF-8 name is clean on the screen and in the prompt" {
    var buffer: [16]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "a\xffb", "a_b" },
        .{ "a\xa0b", "a_b" },
        .{ "\x9b31m", "_31m" },
        .{ "a\xc3", "a_" },
        .{ "a\xe2\x82", "a__" },
        .{ "a\xf0\x9f\x98", "a___" },
        .{ "\xc2\x9bé€😀", "_é€😀" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case[1], graphics.safe_name(&buffer, case[0]));
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var attachments: @import("attachments.zig") = .{};
    defer attachments.clear(testing.allocator);
    try attachments.add(testing.allocator, "a\xff\xe2.png", try png(arena, 16, 16, 0x10));
    const images = try attachments.wire_images(arena);
    try testing.expectEqualStrings("a__.png", images[0].name);
}

/// The start of a WebP image of 320 by 160 pixels, then zeros up to `bytes`.
fn webp(arena: Allocator, bytes: usize) Allocator.Error![]const u8 {
    const START = "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00" ++
        "\x3f\x01\x00\x9f\x00\x00";
    const data = try arena.alloc(u8, bytes);
    @memset(data, 0);
    @memcpy(data[0..START.len], START);
    return data;
}

test "tui images: an image that no copy can be made of goes out whole only when it is small" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const LIMIT = graphics.ORIGINAL_BYTES_MAX;
    var huge_pixels: [2]u32 = .{ 10_000, 10_000 };
    for (&huge_pixels) |*side| side.* = std.mem.nativeToBig(u32, side.*);
    const Case = struct { bytes: usize, webp: bool, drawn: bool };
    for ([_]Case{
        .{ .bytes = LIMIT, .webp = true, .drawn = true },
        .{ .bytes = LIMIT + 3, .webp = true, .drawn = false },
        .{ .bytes = 0, .webp = false, .drawn = false },
    }) |case| {
        var rig: Rig = undefined;
        try rig.init(80, 24, .iterm2);
        defer rig.deinit();
        const arena = rig.arena_state.allocator();
        const data = if (case.webp) try webp(arena, case.bytes) else data: {
            // The header gives more pixels than a decoder may take.
            const small = try arena.dupe(u8, try png(arena, 16, 16, 0x10));
            @memcpy(small[16..24], std.mem.asBytes(&huge_pixels));
            break :data small;
        };
        try rig.load_prompt("big", data);
        const sent = try commands(arena, try rig.frame());
        try testing.expectEqual(case.drawn, sent.len > 0);
        const text = try rig.grid(0, 23);
        try testing.expect(std.mem.find(u8, text, "[Image #1] big") != null);
        const failure = std.mem.find(u8, text, "(the image cannot be drawn)");
        try testing.expectEqual(!case.drawn, failure != null);
    }
}

test "tui images: a drawn row reads a file again only when the file changed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(80, 24, .none);
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const path = try rig.write_file("shot.png", try png(arena, 320, 128, 0x80));
    try rig.load("[{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":" ++
        "{\"tool\":\"read\",\"args\":{\"path\":\"shot.png\"},\"output\":\"ok\"}}]");
    _ = try rig.frame();
    try testing.expect(std.mem.find(u8, try rig.grid(0, 23), "320×128") != null);
    // The file cannot be opened any more, and the row drawn again still has its size.
    const cwd = std.Io.Dir.cwd();
    try cwd.setFilePermissions(testing.io, path, .fromMode(0), .{});
    try rig.resize(70, 24);
    _ = try rig.frame();
    try testing.expect(std.mem.find(u8, try rig.grid(0, 23), "320×128") != null);
    // Another image at the same path gives its own size.
    try cwd.setFilePermissions(testing.io, path, .fromMode(0o600), .{});
    _ = try rig.write_file("shot.png", try png(arena, 160, 64, 0x80));
    try rig.resize(80, 24);
    _ = try rig.frame();
    const text = try rig.grid(0, 23);
    try testing.expect(std.mem.find(u8, text, "160×64") != null);
    try testing.expectEqual(null, std.mem.find(u8, text, "320×128"));
}

test "tui images: two runs in one window use other ids" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const bases = [2]u32{ graphics.run_id_base(0x0123_4567), graphics.run_id_base(0xffff_ffff) };
    try testing.expectEqual([2]u32{ 0x4123_4500, 0x7fff_ff00 }, bases);
    for (bases, [2]u32{ bases[1], bases[0] }) |base, other| {
        var rig: Rig = undefined;
        try rig.init(80, 24, .kitty);
        defer rig.deinit();
        rig.screen.images.id_base = base;
        const arena = rig.arena_state.allocator();
        try rig.load_prompt("shot.png", try png(arena, 320, 128, 0x80));
        const sent = try commands(arena, try rig.frame());
        const own = try arena.print("_Ga=t,f=100,t=d,i={d},", .{base});
        try testing.expect(std.mem.find(u8, sent, own) != null);
        try testing.expectEqual(null, std.mem.find(u8, sent, try arena.print("i={d}", .{other})));
    }
}
