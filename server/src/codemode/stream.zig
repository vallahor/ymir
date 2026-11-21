//! Streamed codemode calls: reads start while the model still writes the script.
//!
//! The deltas of a codemode call's arguments come in as the model writes them. `Decoder` turns
//! the JSON `{"code":"..."}` into the script text as it arrives; another shape (another key, a
//! key before `code`) gives no early start, and the call runs at its end as before. At each new
//! line the prefix of the script up to that line is parsed; when it parses, each `tools.NAME{...}`
//! call with literal arguments to a read tool starts at once, after the gate. Every call with an
//! effect (writes, processes, agents) is held: it waits for the end of the arguments, where the
//! whole script is parsed, checked and run once. The run takes the result of a started read for
//! the first equal call before any call with an effect (codemode.zig, `Prefetched`), so a read
//! never sees a state that a write of the script changed. A read the run does not take ran for
//! nothing; a read has no effect.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Parser = @import("../lua/parser.zig").Parser;
const prerun_module = @import("../policy/prerun.zig");
const catalog_module = @import("catalog.zig");
const codemode = @import("codemode.zig");

const Catalog = catalog_module.Catalog;

/// Reads started early per call at most.
pub const PREFETCH_MAX: u32 = 32;
/// Prefix parses per call at most: past it the rest of the script waits for the end.
pub const PARSES_MAX: u32 = 64;
/// A script past this many bytes starts nothing more early (the parse of each prefix grows).
pub const PREFETCH_SOURCE_MAX: u32 = 64 << 10;
/// The longest key text the decoder reads.
const KEY_MAX: u32 = 16;
/// The longest escape: a surrogate pair, `\uD83D\uDE00`.
const ESCAPE_MAX: u32 = 12;

/// The JSON `{"code":"..."}` of a codemode call, decoded as its bytes arrive.
pub const Decoder = struct {
    state: State = .object,
    key: [KEY_MAX]u8 = undefined,
    key_len: u32 = 0,
    /// The bytes of an escape whose rest has not arrived.
    held: [ESCAPE_MAX]u8 = undefined,
    held_len: u32 = 0,

    pub const State = enum { object, key, key_text, colon, value, code, done, declined };

    /// Decodes `bytes` and appends the script text to `out`. A shape that is not
    /// `{"code":"...` ends in `.declined`; the end of the string in `.done`.
    pub fn feed(decoder: *Decoder, gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!void {
        var index: usize = 0;
        while (index < bytes.len) {
            switch (decoder.state) {
                .done, .declined => return,
                .code => {
                    index = try decoder.code_bytes(gpa, out, bytes, index);
                    continue;
                },
                else => {},
            }
            const c = bytes[index];
            index += 1;
            const space = c == ' ' or c == '\n' or c == '\r' or c == '\t';
            switch (decoder.state) {
                .object => decoder.state = if (space) .object else if (c == '{') .key else .declined,
                .key => decoder.state = if (space) .key else if (c == '"') .key_text else .declined,
                .key_text => {
                    if (c == '"') {
                        const is_code = std.mem.eql(u8, decoder.key[0..decoder.key_len], "code");
                        decoder.state = if (is_code) .colon else .declined;
                    } else if (c == '\\' or decoder.key_len == KEY_MAX) {
                        decoder.state = .declined;
                    } else {
                        decoder.key[decoder.key_len] = c;
                        decoder.key_len += 1;
                    }
                },
                .colon => decoder.state = if (space) .colon else if (c == ':') .value else .declined,
                .value => decoder.state = if (space) .value else if (c == '"') .code else .declined,
                .code, .done, .declined => unreachable,
            }
        }
    }

    /// The string bytes from `start`: plain bytes go out as they are, an escape is decoded
    /// when all of it arrived, else held. The index after the bytes used.
    fn code_bytes(decoder: *Decoder, gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8, start: usize) Allocator.Error!usize {
        assert(decoder.state == .code);
        var index = start;
        if (decoder.held_len > 0) {
            // Complete the held escape one byte at a time: it is at most ESCAPE_MAX bytes.
            while (index < bytes.len and decoder.held_len < ESCAPE_MAX) {
                decoder.held[decoder.held_len] = bytes[index];
                decoder.held_len += 1;
                index += 1;
                switch (try decoder.escape(gpa, out, decoder.held[0..decoder.held_len])) {
                    .partial => {},
                    .bad => {
                        decoder.state = .declined;
                        return bytes.len;
                    },
                    .used => |used| {
                        // The escape took `used` bytes of the held ones; give back the rest.
                        const extra = decoder.held_len - used;
                        index -= extra;
                        decoder.held_len = 0;
                        break;
                    },
                }
            }
            if (decoder.held_len > 0) return index;
        }
        while (index < bytes.len) {
            const c = bytes[index];
            if (c == '"') {
                decoder.state = .done;
                return bytes.len;
            }
            if (c != '\\') {
                const plain_end = std.mem.findAnyPos(u8, bytes, index, "\"\\") orelse bytes.len;
                try out.appendSlice(gpa, bytes[index..plain_end]);
                index = plain_end;
                continue;
            }
            const rest = bytes[index..@min(bytes.len, index + ESCAPE_MAX)];
            switch (try decoder.escape(gpa, out, rest)) {
                .used => |used| index += used,
                .bad => {
                    decoder.state = .declined;
                    return bytes.len;
                },
                .partial => {
                    @memcpy(decoder.held[0..rest.len], rest);
                    decoder.held_len = @intCast(rest.len);
                    return bytes.len;
                },
            }
        }
        return index;
    }

    const Escape = union(enum) { used: u32, partial, bad };

    /// One escape at the start of `text` (`text[0]` is the backslash).
    fn escape(decoder: *Decoder, gpa: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!Escape {
        _ = decoder;
        assert(text.len > 0 and text[0] == '\\');
        if (text.len < 2) return .partial;
        const simple: ?u8 = switch (text[1]) {
            '"' => '"',
            '\\' => '\\',
            '/' => '/',
            'b' => 8,
            'f' => 12,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => null,
            else => return .bad,
        };
        if (simple) |byte| {
            try out.append(gpa, byte);
            return .{ .used = 2 };
        }
        if (text.len < 6) return .partial;
        const high = std.fmt.parseInt(u21, text[2..6], 16) catch return .bad;
        var point: u21 = high;
        var used: u32 = 6;
        if (high >= 0xD800 and high < 0xDC00) {
            if (text.len < 12) return .partial;
            if (text[6] != '\\' or text[7] != 'u') return .bad;
            const low = std.fmt.parseInt(u21, text[8..12], 16) catch return .bad;
            if (low < 0xDC00 or low >= 0xE000) return .bad;
            point = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
            used = 12;
        } else if (high >= 0xDC00 and high < 0xE000) {
            return .bad;
        }
        var buffer: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(point, &buffer) catch return .bad;
        try out.appendSlice(gpa, buffer[0..n]);
        return .{ .used = used };
    }
};

/// One codemode call while its arguments stream: the decoded script and the reads it started.
pub const Stream = struct {
    gpa: Allocator,
    /// The texts of the started reads: they live until `destroy`.
    memory: std.heap.ArenaAllocator,
    catalog: Catalog,
    gate: ?codemode.Gate,
    decoder: Decoder = .{},
    code: std.ArrayList(u8) = .empty,
    /// The bytes of the script the last parse read.
    parsed_len: u32 = 0,
    parses: u32 = 0,
    prefetched: std.ArrayList(codemode.Prefetched) = .empty,
    /// The started reads stop with it; nothing sets it before `destroy` waits for them.
    stop: std.atomic.Value(bool) = .init(false),

    pub fn create(gpa: Allocator, catalog: Catalog, gate: ?codemode.Gate) Allocator.Error!*Stream {
        const stream = try gpa.create(Stream);
        stream.* = .{ .gpa = gpa, .memory = .init(gpa), .catalog = catalog, .gate = gate };
        return stream;
    }

    /// Waits for the reads the run did not take, then frees the stream.
    pub fn destroy(stream: *Stream) void {
        stream.drain();
        stream.code.deinit(stream.gpa);
        stream.memory.deinit();
        stream.gpa.destroy(stream);
    }

    /// The started reads, for codemode's `Options.prefetched`.
    pub fn reads(stream: *Stream) []codemode.Prefetched {
        return stream.prefetched.items;
    }

    /// Each started call is waited for once (the catalog's rule): the ones the run did not take.
    fn drain(stream: *Stream) void {
        var scratch: std.heap.ArenaAllocator = .init(stream.gpa);
        defer scratch.deinit();
        for (stream.prefetched.items) |*call| {
            if (call.used) continue;
            call.used = true;
            // The result is dropped either way; the wait only ends the call.
            _ = stream.catalog.wait(call.id, scratch.allocator()) catch |e| switch (e) {
                error.OutOfMemory => continue,
            };
            _ = scratch.reset(.retain_capacity);
        }
    }

    /// One delta of the arguments. A delta that cannot be used ends the early starts only: the
    /// call still runs whole at its end.
    pub fn feed(stream: *Stream, delta: []const u8) Allocator.Error!void {
        if (stream.decoder.state == .declined) return;
        const before = stream.code.items.len;
        try stream.decoder.feed(stream.gpa, &stream.code, delta);
        if (stream.code.items.len > codemode.SOURCE_MAX) {
            stream.decoder.state = .declined;
            return;
        }
        if (stream.code.items.len == before) return;
        if (stream.parses >= PARSES_MAX or stream.prefetched.items.len >= PREFETCH_MAX) return;
        const end = std.mem.findScalarLast(u8, stream.code.items, '\n') orelse return;
        if (end <= stream.parsed_len or end > PREFETCH_SOURCE_MAX) return;
        stream.parsed_len = @intCast(end);
        stream.parses += 1;
        try stream.start_reads(stream.code.items[0..end]);
    }

    /// Parses `prefix`; when it parses, starts its literal read calls not started yet.
    fn start_reads(stream: *Stream, prefix: []const u8) Allocator.Error!void {
        var parser: Parser = undefined;
        parser.init(stream.gpa);
        defer parser.deinit();
        // A prefix that ends inside a statement or a block does not parse: it waits for more.
        if (!try parser.parse(prefix, .{})) return;
        var scratch: std.heap.ArenaAllocator = .init(stream.gpa);
        defer scratch.deinit();
        const calls = try prerun_module.literal_calls(scratch.allocator(), &parser.ast);
        const arena = stream.memory.allocator();
        for (calls) |call| {
            if (!call.native) continue;
            if (stream.prefetched.items.len >= PREFETCH_MAX) return;
            const tool = stream.catalog.find(call.name) orelse continue;
            if (tool.effect != .read or tool.nested_refusal != null) continue;
            if (stream.started(call.name, call.args)) continue;
            if (stream.gate) |gate| {
                const refused = try gate.check(gate.context, scratch.allocator(), call.name, call.args);
                if (refused.len > 0) continue;
            }
            const name = try arena.dupe(u8, tool.name);
            const args = try arena.dupe(u8, call.args);
            try stream.prefetched.ensureUnusedCapacity(arena, 1);
            const id = stream.catalog.start(name, args, true, &stream.stop) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnknownTool => continue,
            };
            stream.prefetched.appendAssumeCapacity(.{ .name = name, .args_json = args, .id = id });
        }
    }

    fn started(stream: *const Stream, name: []const u8, args: []const u8) bool {
        for (stream.prefetched.items) |call| {
            if (std.mem.eql(u8, call.name, name) and std.mem.eql(u8, call.args_json, args)) return true;
        }
        return false;
    }
};

const testing = std.testing;

fn decode_in_pieces(text: []const u8, piece: usize) !struct { code: []u8, state: Decoder.State } {
    var decoder: Decoder = .{};
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var index: usize = 0;
    while (index < text.len) : (index += piece) {
        try decoder.feed(testing.allocator, &out, text[index..@min(text.len, index + piece)]);
    }
    return .{ .code = try out.toOwnedSlice(testing.allocator), .state = decoder.state };
}

test "codemode stream: the code string decodes in any pieces, escapes held until whole" {
    const args =
        \\ { "code" : "print(\"a\\tb\")\nx = '\u00e9\ud83d\ude00'" }
    ;
    const want = "print(\"a\\tb\")\nx = '\u{e9}\u{1F600}'";
    for ([_]usize{ 1, 2, 3, 5, 7, args.len }) |piece| {
        const got = try decode_in_pieces(args, piece);
        defer testing.allocator.free(got.code);
        try testing.expectEqualStrings(want, got.code);
        try testing.expectEqual(Decoder.State.done, got.state);
    }
}

test "codemode stream: another shape gives no early start" {
    for ([_][]const u8{ "{\"other\":1,\"code\":\"x\"}", "[\"code\"]", "{\"code\":1}", "{\"code\":\"\\q\"}", "{\"code\":\"\\udc00\"}" }) |args| {
        const got = try decode_in_pieces(args, 1);
        defer testing.allocator.free(got.code);
        try testing.expectEqual(Decoder.State.declined, got.state);
    }
}
