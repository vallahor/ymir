//! Compile-verified examples for references/comptime.md (Zig 0.17.1).
//! Run: zig test checks/comptime.zig  (also with -OReleaseFast)
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;

// 1. Edge decode. A closed set of names becomes an enum once, where the text enters. A tag
// can hold any bytes with @"...", so a wire name such as "item/read" is the tag itself and
// `std.meta.stringToEnum` (a comptime StaticStringMap of the tag names) decodes it.
const Method = enum(u8) {
    initialize,
    @"item/read",
    @"item/update",
    @"group/list",
};

fn method_from_name(name: []const u8) error{UnknownMethod}!Method {
    return std.meta.stringToEnum(Method, name) orelse error.UnknownMethod;
}

// Names that differ from the tags, or aliases: one map built at compile time into rodata.
const Mode = enum(u8) { full, ask, read_only };

const mode_by_name = std.StaticStringMap(Mode).initComptime(.{
    .{ "full", .full },
    .{ "ask", .ask },
    .{ "read-only", .read_only },
    .{ "readonly", .read_only },
});

fn mode_from_name(name: []const u8) error{UnknownMode}!Mode {
    return mode_by_name.get(name) orelse error.UnknownMode;
}

// 2. The way out. `@tagName` when the tags are the wire names; else a comptime EnumArray. Its
// `init` takes a struct with one field per tag and no default, so a new tag without a name is
// a compile error, not a missing string at run time.
const mode_names = std.EnumArray(Mode, []const u8).init(.{
    .full = "full",
    .ask = "ask",
    .read_only = "read-only",
});

fn mode_name(mode: Mode) []const u8 {
    return mode_names.get(mode);
}

// 3. Dispatch. `inline else` makes one arm per tag; `@field(Handlers, @tagName(tag))` finds the
// handler by name, so a tag without a handler is a compile error. The call is direct.
const Handlers = struct {
    pub fn initialize() u32 {
        return 1;
    }
    pub fn @"item/read"() u32 {
        return 2;
    }
    pub fn @"item/update"() u32 {
        return 3;
    }
    pub fn @"group/list"() u32 {
        return 4;
    }
};

fn dispatch(method: Method) u32 {
    switch (method) {
        inline else => |tag| return @field(Handlers, @tagName(tag))(),
    }
}

// 4. Field-driven code. One lookup turns a key into a field enum; `inline else` then knows the
// field name and type at compile time. Compare: an `inline for` over the fields with
// `std.mem.eql` per field (json/static.zig) does one compare per field for each key.
const Limits = struct {
    turns_max: u32 = 50,
    timeout_ms: u32 = 120_000,
    verbose: bool = false,
};

const LimitsField = std.meta.FieldEnum(Limits);

fn set_limit(limits: *Limits, key: []const u8, value: []const u8) error{
    UnknownKey,
    InvalidValue,
}!void {
    const field = std.meta.stringToEnum(LimitsField, key) orelse return error.UnknownKey;
    switch (field) {
        inline else => |tag| {
            const name = @tagName(tag);
            @field(limits, name) = try parse_value(@FieldType(Limits, name), value);
        },
    }
}

fn parse_value(comptime T: type, text: []const u8) error{InvalidValue}!T {
    switch (@typeInfo(T)) {
        .int => return std.fmt.parseInt(T, text, 10) catch error.InvalidValue,
        .bool => {
            const Bool = enum { false, true };
            const value = std.meta.stringToEnum(Bool, text) orelse return error.InvalidValue;
            return value == .true;
        },
        else => @compileError("no parser for " ++ @typeName(T)),
    }
}

// 5. A generic type checks its arguments at compile time. Each distinct argument list makes
// one type (memoized), so `Ring(u32, 8)` twice is the same type. The start value is a
// declaration, so a caller writes `var ring: Ring(u32, 8) = .empty;`.
fn Ring(comptime T: type, comptime capacity: u32) type {
    if (!std.math.isPowerOfTwo(capacity)) {
        const message = "Ring capacity {d} is not a power of two";
        @compileError(std.fmt.comptimePrint(message, .{capacity}));
    }
    return struct {
        items: [capacity]T,
        head: u32,
        count: u32,

        const Self = @This();
        const mask = capacity - 1;

        pub const empty: Self = .{ .items = undefined, .head = 0, .count = 0 };

        pub fn push(self: *Self, item: T) error{Full}!void {
            if (self.count == capacity) return error.Full;
            self.items[(self.head + self.count) & mask] = item;
            self.count += 1;
        }

        pub fn pop(self: *Self) ?T {
            if (self.count == 0) return null;
            const item = self.items[self.head];
            self.head = (self.head + 1) & mask;
            self.count -= 1;
            return item;
        }
    };
}

// 6. A table built at compile time: a labeled block runs once in the compiler. The result is a
// constant array; a lookup is one load.
const hex_value: [256]u8 = table: {
    var table: [256]u8 = @splat(0xff);
    for ("0123456789", 0..) |c, i| table[c] = @intCast(i);
    for ("abcdef", 10..) |c, i| table[c] = @intCast(i);
    for ("ABCDEF", 10..) |c, i| table[c] = @intCast(i);
    break :table table;
};

// 7. Optional hook. A generic function checks for a declaration at compile time, as
// json/static.zig does with `jsonParse` and Io/Writer.zig with `format`. A type without the
// hook takes the default path; the check costs nothing at run time. The TODO is the form that
// the project asks for an `anytype` parameter (style-safety.md section 5).
fn describe(
    // TODO: `anytype`, because the hook test needs the type of the argument. Possible fix: a
    // `comptime T: type` parameter in front, so that the signature names the type.
    value: anytype,
) []const u8 {
    const T = @TypeOf(value);
    if (comptime std.meta.hasMethod(T, "describe")) return value.describe();
    return @typeName(T);
}

const Named = struct {
    pub fn describe(_: Named) []const u8 {
        return "named";
    }
};

comptime {
    assert(@sizeOf(Method) == 1);
    assert(hex_value['f'] == 15);
}

test "edge decode: every tag round-trips, unknown text is an error" {
    inline for (comptime std.enums.values(Method)) |method| {
        try std.testing.expectEqual(method, try method_from_name(@tagName(method)));
    }
    try std.testing.expectError(error.UnknownMethod, method_from_name("item/reed"));
    try std.testing.expectError(error.UnknownMethod, method_from_name(""));
}

test "alias map and the comptime name table agree" {
    try std.testing.expectEqual(Mode.read_only, try mode_from_name("readonly"));
    for (std.enums.values(Mode)) |mode| {
        try std.testing.expectEqual(mode, try mode_from_name(mode_name(mode)));
    }
    try std.testing.expectError(error.UnknownMode, mode_from_name("Full"));
}

test "the comptime map agrees with a linear compare on seeded random keys" {
    const names = [_][]const u8{ "full", "ask", "read-only", "readonly", "fulll", "as", "" };
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    for (0..1000) |_| {
        const name = names[random.uintLessThan(usize, names.len)];
        var linear: ?Mode = null;
        for (mode_by_name.keys(), mode_by_name.values()) |key, value| {
            if (std.mem.eql(u8, key, name)) linear = value;
        }
        try std.testing.expectEqual(linear, mode_by_name.get(name));
    }
}

test "dispatch reaches the handler of each tag" {
    try std.testing.expectEqual(1, dispatch(.initialize));
    try std.testing.expectEqual(4, dispatch(.@"group/list"));
}

test "field-driven set: typed parse per field, unknown key and bad value" {
    var limits: Limits = .{};
    try set_limit(&limits, "turns_max", "7");
    try set_limit(&limits, "verbose", "true");
    try std.testing.expectEqual(7, limits.turns_max);
    try std.testing.expect(limits.verbose);
    try std.testing.expectError(error.UnknownKey, set_limit(&limits, "turns", "7"));
    try std.testing.expectError(error.InvalidValue, set_limit(&limits, "timeout_ms", "soon"));
}

test "generic ring: fills, refuses, drains in order" {
    var ring: Ring(u32, 4) = .empty;
    for (0..4) |i| try ring.push(@intCast(i));
    try std.testing.expectError(error.Full, ring.push(9));
    try std.testing.expectEqual(0, ring.pop());
    try std.testing.expect(Ring(u32, 4) == @TypeOf(ring));
}

test "optional hook: used when present, default otherwise" {
    try std.testing.expectEqualStrings("named", describe(Named{}));
    try std.testing.expectEqualStrings("u32", describe(@as(u32, 1)));
}

test "comptime table" {
    try std.testing.expectEqual(10, hex_value['A']);
    try std.testing.expectEqual(0xff, hex_value['g']);
}

// 8. A codec driven by `@typeInfo`: one encoder and one decoder serve every plain type. The
// type is the schema, so a new field or variant is encoded with no new code, and a type the
// codec cannot handle is a compile error that names it.
fn encode(
    w: *Io.Writer,
    // TODO: `anytype`, because the codec reads the type of each field from the value.
    // Possible fix: `comptime T: type, value: T`, as `decode` has.
    value: anytype,
) Io.Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try w.writeByte(@intFromBool(value)),
        .int => |info| try w.writeInt(@Int(info.signedness, wire_bits(info.bits)), value, .little),
        .@"enum" => try encode(w, @backingInt(value)),
        .optional => if (value) |child| {
            try w.writeByte(1);
            try encode(w, child);
        } else try w.writeByte(0),
        .array => for (value) |item| try encode(w, item),
        .@"struct" => |info| inline for (info.field_names) |name| {
            try encode(w, @field(value, name));
        },
        .@"union" => |info| {
            const Tag = info.tag_type orelse @compileError(@typeName(T) ++ " has no tag");
            try encode(w, @as(Tag, value));
            switch (value) {
                inline else => |payload| try encode(w, payload),
            }
        },
        else => @compileError("no encoder for " ++ @typeName(T)),
    }
}

const DecodeError = Io.Reader.Error || error{InvalidValue};

fn decode(comptime T: type, r: *Io.Reader) DecodeError!T {
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return switch (try r.takeByte()) {
            0 => false,
            1 => true,
            else => error.InvalidValue,
        },
        .int => |info| {
            const wide = try r.takeInt(@Int(info.signedness, wire_bits(info.bits)), .little);
            return std.math.cast(T, wide) orelse error.InvalidValue;
        },
        .@"enum" => |info| {
            return std.enums.fromInt(T, try decode(info.tag_type, r)) orelse error.InvalidValue;
        },
        .optional => |info| return switch (try r.takeByte()) {
            0 => null,
            1 => try decode(info.child, r),
            else => error.InvalidValue,
        },
        .array => |info| {
            var out: T = undefined;
            for (&out) |*item| item.* = try decode(info.child, r);
            return out;
        },
        .@"struct" => |info| {
            var out: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| {
                @field(out, name) = try decode(Field, r);
            }
            return out;
        },
        .@"union" => |info| {
            const Tag = info.tag_type orelse @compileError(@typeName(T) ++ " has no tag");
            switch (try decode(Tag, r)) {
                inline else => |tag| {
                    const Payload = @FieldType(T, @tagName(tag));
                    return @unionInit(T, @tagName(tag), try decode(Payload, r));
                },
            }
        },
        else => @compileError("no decoder for " ++ @typeName(T)),
    }
}

fn wire_bits(comptime bits: u16) u16 {
    return std.mem.alignForward(u16, bits, 8);
}

const Tone = enum { calm, loud };
const Message = union(enum) {
    ping,
    move: struct { x: i16, y: i16 },
    say: struct { tone: Tone, code: ?u32, rgb: [3]u8, urgent: bool },
};

test "codec: every variant round-trips, a bad tag is an error" {
    const messages = [_]Message{
        .ping,
        .{ .move = .{ .x = -3, .y = 400 } },
        .{ .say = .{ .tone = .loud, .code = 7, .rgb = .{ 1, 2, 3 }, .urgent = true } },
        .{ .say = .{ .tone = .calm, .code = null, .rgb = @splat(0), .urgent = false } },
    };
    var buffer: [64]u8 = undefined;
    for (messages) |message| {
        var w: Io.Writer = .fixed(&buffer);
        try encode(&w, message);
        var r: Io.Reader = .fixed(w.buffered());
        try std.testing.expectEqualDeep(message, try decode(Message, &r));
        try std.testing.expectEqual(0, r.bufferedLen());
    }
    var bad: Io.Reader = .fixed(&.{9});
    try std.testing.expectError(error.InvalidValue, decode(Message, &bad));
    var short: Io.Reader = .fixed(&.{ 1, 0 });
    try std.testing.expectError(error.EndOfStream, decode(Message, &short));
}

// 9. Typed dispatch. The handlers are the one list: `DeclEnum` derives the method enum from
// them, and each arm reads the argument type from the handler's own signature.
const Rpc = struct {
    pub fn ping(_: void) u32 {
        return 0;
    }
    pub fn add(args: struct { a: u32, b: u32 }) u32 {
        return args.a + args.b;
    }
    pub fn scale(args: struct { value: u32, by: ?u8 }) u32 {
        return args.value * (args.by orelse 2);
    }
};
const RpcMethod = std.meta.DeclEnum(Rpc);

fn call(method: RpcMethod, r: *Io.Reader) DecodeError!u32 {
    switch (method) {
        inline else => |tag| {
            const handler = @field(Rpc, @tagName(tag));
            const Args = @typeInfo(@TypeOf(handler)).@"fn".param_types[0].?;
            return handler(try decode(Args, r));
        },
    }
}

test "typed dispatch: each handler gets its own argument type" {
    var buffer: [16]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try encode(&w, .{ .a = @as(u32, 2), .b = @as(u32, 40) });
    var r: Io.Reader = .fixed(w.buffered());
    try std.testing.expectEqual(42, try call(.add, &r));
    try std.testing.expectEqual(.scale, std.meta.stringToEnum(RpcMethod, "scale"));
    var empty: Io.Reader = .fixed("");
    try std.testing.expectEqual(0, try call(.ping, &empty));
}

// 10. Types from data. `Partial(T)` has every field of `T` as an optional that defaults to
// null; `OneOf(T)` is a tagged union with one variant per field of `T`.
fn Partial(comptime T: type) type {
    const info = @typeInfo(T).@"struct";
    var types: [info.field_names.len]type = undefined;
    var attrs: [info.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (info.field_types, &types, &attrs) |Field, *Optional, *attr| {
        Optional.* = ?Field;
        attr.* = .{ .default_value_ptr = &@as(?Field, null) };
    }
    return @Struct(.auto, null, info.field_names, &types, &attrs);
}

fn apply(comptime T: type, base: *T, patch: Partial(T)) void {
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (@field(patch, name)) |value| @field(base, name) = value;
    }
}

fn OneOf(comptime T: type) type {
    const info = @typeInfo(T).@"struct";
    return @Union(.auto, std.meta.FieldEnum(T), info.field_names, info.field_types, &@splat(.{}));
}

test "reified struct and union follow the source type" {
    var limits: Limits = .{};
    apply(Limits, &limits, .{ .turns_max = 7, .verbose = true });
    try std.testing.expectEqual(Limits{ .turns_max = 7, .verbose = true }, limits);

    const change: OneOf(Limits) = .{ .timeout_ms = 5 };
    switch (change) {
        inline else => |value, tag| @field(limits, @tagName(tag)) = value,
    }
    try std.testing.expectEqual(5, limits.timeout_ms);
    try std.testing.expectEqual(std.meta.FieldEnum(Limits), std.meta.Tag(OneOf(Limits)));
}

// 11. A contract for a comptime type: check it once, at the top of the generic code, with a
// message that names the type, the declaration and the expected signature.
fn Counted(comptime Sink: type) type {
    const Expected = fn (*Sink, []const u8) void;
    if (!std.meta.hasFn(Sink, "write")) {
        @compileError(@typeName(Sink) ++ " needs `pub fn write(*Sink, []const u8) void`");
    }
    if (@TypeOf(Sink.write) != Expected) @compileError(std.fmt.comptimePrint(
        "{s}.write is `{s}`, expected `{s}`",
        .{ @typeName(Sink), @typeName(@TypeOf(Sink.write)), @typeName(Expected) },
    ));
    return struct {
        sink: Sink,
        bytes: u64 = 0,

        pub fn write(self: *@This(), bytes: []const u8) void {
            self.bytes += bytes.len;
            self.sink.write(bytes);
            if (comptime @hasDecl(Sink, "flush")) self.sink.flush();
        }
    };
}

const Tail = struct {
    last: u8 = 0,
    pub fn write(tail: *Tail, bytes: []const u8) void {
        if (bytes.len > 0) tail.last = bytes[bytes.len - 1];
    }
};

test "comptime contract: a conforming type is accepted" {
    var counted: Counted(Tail) = .{ .sink = .{} };
    counted.write("abc");
    try std.testing.expectEqual(3, counted.bytes);
    try std.testing.expectEqual('c', counted.sink.last);
}

// 12. Text built at compile time from a type: names, types and defaults stay in step with
// the struct. The result is one constant string.
fn usage(comptime T: type) []const u8 {
    return comptime text: {
        const info = @typeInfo(T).@"struct";
        var text: []const u8 = "";
        for (info.field_names, info.field_types, info.field_attrs) |name, Field, attr| {
            text = text ++ std.fmt.comptimePrint("--{s}=<{s}>", .{ name, @typeName(Field) });
            if (attr.defaultValue(Field)) |default| {
                text = text ++ std.fmt.comptimePrint(" (default {any})", .{default});
            }
            text = text ++ "\n";
        }
        break :text text;
    };
}

test "comptime text from fields and defaults" {
    try std.testing.expectEqualStrings(
        \\--turns_max=<u32> (default 50)
        \\--timeout_ms=<u32> (default 120000)
        \\--verbose=<bool> (default false)
        \\
    , usage(Limits));
}

// 13. Text only at the edges. A script line parses whole into a tagged union before anything
// runs: the verb is an enum, each argument has its type (a key enum, a modifier set, a target
// that is text or a point, a number). The runner switches on the union and never reads the line
// again. A drawn text to find is user content, so it stays text. An id with a fixed format
// becomes an integer at the edge: ids then compare with `==` and hash as integers.
const Key = enum(u8) { enter, escape, tab, backspace, left, right };
const Modifier = enum(u8) { shift, alt, cmd, ctrl };
const Modifiers = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    cmd: bool = false,
    ctrl: bool = false,
    reserved: u4 = 0,
};
const Target = union(enum) {
    text: []const u8, // points into the script buffer, which outlives the commands
    point: struct { x: f32, y: f32 },
};
const Command = union(enum) {
    click: struct { target: Target, modifiers: Modifiers },
    key: struct { key: Key, modifiers: Modifiers },
    wait: struct { target: Target, timeout_ms: u32 },
};
const Verb = std.meta.Tag(Command);
const CommandError = error{
    Empty,
    UnknownVerb,
    UnknownKey,
    UnknownModifier,
    MissingArgument,
    ExtraArgument,
    BadNumber,
};
const command_words_max = 8;

fn command_parse(line: []const u8) CommandError!Command {
    var words: [command_words_max][]const u8 = undefined;
    var count: u32 = 0;
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    while (it.next()) |word| {
        if (count == command_words_max) return error.ExtraArgument;
        words[count] = word;
        count += 1;
    }
    if (count == 0) return error.Empty;
    const verb = std.meta.stringToEnum(Verb, words[0]) orelse return error.UnknownVerb;
    const args = words[1..count];
    switch (verb) {
        .click => {
            var used: u32 = 0;
            const target = try target_parse(args, &used);
            const modifiers = try modifiers_parse(args[used..]);
            return .{ .click = .{ .target = target, .modifiers = modifiers } };
        },
        .key => {
            if (args.len == 0) return error.MissingArgument;
            const key = std.meta.stringToEnum(Key, args[0]) orelse return error.UnknownKey;
            return .{ .key = .{ .key = key, .modifiers = try modifiers_parse(args[1..]) } };
        },
        .wait => {
            var used: u32 = 0;
            const target = try target_parse(args, &used);
            if (args.len - used > 1) return error.ExtraArgument;
            var timeout_ms: u32 = 1000;
            if (args.len > used) timeout_ms = try number_parse(u32, args[used]);
            return .{ .wait = .{ .target = target, .timeout_ms = timeout_ms } };
        },
    }
}

// A target is a quoted text ("Send", no spaces in this example) or two numbers: x y.
fn target_parse(args: []const []const u8, used: *u32) CommandError!Target {
    if (args.len == 0) return error.MissingArgument;
    const first = args[0];
    if (first.len >= 2 and first[0] == '"' and first[first.len - 1] == '"') {
        used.* = 1;
        return .{ .text = first[1 .. first.len - 1] };
    }
    if (args.len < 2) return error.MissingArgument;
    used.* = 2;
    const x = try number_parse(f32, args[0]);
    const y = try number_parse(f32, args[1]);
    return .{ .point = .{ .x = x, .y = y } };
}

fn modifiers_parse(args: []const []const u8) CommandError!Modifiers {
    var modifiers: Modifiers = .{};
    for (args) |word| {
        const modifier = std.meta.stringToEnum(Modifier, word) orelse return error.UnknownModifier;
        switch (modifier) {
            .shift => modifiers.shift = true,
            .alt => modifiers.alt = true,
            .cmd => modifiers.cmd = true,
            .ctrl => modifiers.ctrl = true,
        }
    }
    return modifiers;
}

fn number_parse(comptime T: type, word: []const u8) error{BadNumber}!T {
    return switch (@typeInfo(T)) {
        .float => std.fmt.parseFloat(T, word) catch error.BadNumber,
        .int => std.fmt.parseInt(T, word, 10) catch error.BadNumber,
        else => @compileError("number_parse: an int or a float"),
    };
}

// Past the edge: a switch on the union, with no text compare. A new verb fails this switch.
fn command_cost_ms(command: Command) u32 {
    return switch (command) {
        .click => |click| if (click.modifiers.cmd) 20 else 10,
        .key => |key| switch (key.key) {
            .enter => 50,
            .escape, .tab, .backspace, .left, .right => 5,
        },
        .wait => |wait| wait.timeout_ms,
    };
}

// An open set with a fixed format: "s_" and 16 hex digits is a u64. Text again only to show it.
const SessionId = enum(u64) { _ };
const session_id_prefix = "s_";
const session_id_text_size = session_id_prefix.len + 16;

fn session_id_parse(text: []const u8) error{BadSessionId}!SessionId {
    if (text.len != session_id_text_size) return error.BadSessionId;
    if (!std.mem.eql(u8, text[0..session_id_prefix.len], session_id_prefix)) {
        return error.BadSessionId; // the one text compare, at the edge
    }
    const raw = std.fmt.parseInt(u64, text[session_id_prefix.len..], 16) catch {
        return error.BadSessionId;
    };
    return @fromBackingInt(raw);
}

fn session_id_text(id: SessionId, buffer: *[session_id_text_size]u8) []const u8 {
    // The size is exact: a u64 has 16 hex digits with the zero padding.
    const format = session_id_prefix ++ "{x:0>16}";
    return std.mem.print(buffer, format, .{@backingInt(id)}) catch unreachable;
}

test "edge parse: a line becomes a typed command, bad words fail before anything runs" {
    const click = try command_parse("click \"Send\" cmd shift");
    try std.testing.expectEqualStrings("Send", click.click.target.text);
    try std.testing.expect(click.click.modifiers.cmd and click.click.modifiers.shift);
    try std.testing.expect(!click.click.modifiers.alt);

    const at = try command_parse("click 10 20.5");
    try std.testing.expectEqual(@as(f32, 20.5), at.click.target.point.y);

    const key = try command_parse("key enter ctrl");
    try std.testing.expectEqual(Key.enter, key.key.key);
    try std.testing.expectEqual(@as(u32, 50), command_cost_ms(key));

    const wait = try command_parse("wait \"Ready\" 3000");
    try std.testing.expectEqual(@as(u32, 3000), command_cost_ms(wait));
    const wait_default = try command_parse("wait \"Ready\"");
    try std.testing.expectEqual(@as(u32, 1000), wait_default.wait.timeout_ms);

    try std.testing.expectError(error.Empty, command_parse("   "));
    try std.testing.expectError(error.UnknownVerb, command_parse("klick 1 2"));
    try std.testing.expectError(error.UnknownKey, command_parse("key enterr"));
    try std.testing.expectError(error.UnknownModifier, command_parse("key enter hyper"));
    try std.testing.expectError(error.MissingArgument, command_parse("click 10"));
    try std.testing.expectError(error.BadNumber, command_parse("click 10 high"));
    try std.testing.expectError(error.ExtraArgument, command_parse("wait \"Ready\" 1 2"));
    try std.testing.expectError(error.ExtraArgument, command_parse("key a b c d e f g h i"));
}

test "edge parse: an id with a fixed format is an integer inside" {
    const id = try session_id_parse("s_7fb283802be627bb");
    try std.testing.expectEqual(@as(u64, 0x7fb283802be627bb), @backingInt(id));
    try std.testing.expect(id == try session_id_parse("s_7fb283802be627bb"));
    var buffer: [session_id_text_size]u8 = undefined;
    try std.testing.expectEqualStrings("s_7fb283802be627bb", session_id_text(id, &buffer));
    const ten: SessionId = @fromBackingInt(10);
    try std.testing.expectEqualStrings("s_000000000000000a", session_id_text(ten, &buffer));
    try std.testing.expectError(error.BadSessionId, session_id_parse("x_7fb283802be627bb"));
    try std.testing.expectError(error.BadSessionId, session_id_parse("s_7fb283802be627b"));
    try std.testing.expectError(error.BadSessionId, session_id_parse("s_7fb283802be627bz"));
}
