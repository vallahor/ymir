//! Why a request's cached prefix changed, and the run's cache diagnostics.
//!
//! Each request is digested before it goes out: its identity (provider, model, cache key,
//! session, thinking, wire, the cache life and the run's fold and rewind counts), its system
//! text, its tool catalog and its message history. The digests are compared with the run's
//! previous request (`Diagnostics`) and with the agent's previous request across runs (`Seen`):
//! the first gives the `cacheDiagnostics` counts of the `run_stats` line, the second the cause
//! (`Why`) that the `call_stats` line and the transcript keep as `cacheWhy` and `cacheWhyBytes`.
//! Only digests and counts are kept, never prompt text. Local continuity is not evidence of a
//! provider cache hit.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const Wire = @import("../providers/descriptor.zig").Wire;
const codec = @import("../wire/codec.zig");

const Writer = std.Io.Writer;
const XxHash3 = std.hash.XxHash3;

/// Why a request's cached prefix changed. `new`: the first request (no pin); `cwd`,
/// `instructions`, `skills`, `preference`: that user part of the system text (`user`: one of
/// them, which one is not known); `tools`: the tool catalog; `system`: the system text;
/// `model`: the model or the thinking sent; `fold`, `rewind`: the history was rewritten; `cold`:
/// the cache life ran out by the clock; `ttl`: the cache life switched; `key`: the provider,
/// wire, session or cache key; `history`: the message prefix changed otherwise.
pub const Cause = enum(u8) {
    none,
    new,
    cwd,
    instructions,
    skills,
    preference,
    user,
    tools,
    system,
    model,
    fold,
    rewind,
    cold,
    ttl,
    key,
    history,

    /// The text of `cacheWhy`: "" for none.
    pub fn name(cause: Cause) []const u8 {
        return switch (cause) {
            .none => "",
            else => @tagName(cause),
        };
    }
};

/// A cause and the size of the changed part in bytes (0: not one known part).
pub const Why = struct {
    cause: Cause = .none,
    bytes: u64 = 0,
};

/// Why the prefix pin adopts the fresh prefix: no pin yet, the tool names or schemas, a user
/// part, the model or the thinking sent, a fold or a rewind, or a cold cache.
pub const Adoption = enum { tools, user, model, rewrite, cold, new };

/// What the prefix pin did for a request: kept (`adopted` null) or adopted, with the cause of
/// the adoption, and whether the cache was cold by the clock.
pub const PinFacts = struct {
    adopted: ?Adoption = null,
    cold: bool = false,
    /// The adoption's cause, its part named.
    cause: Why = .{},
};

/// The one-hour cache life (Anthropic's long cache).
pub const CACHE_LIFE_LONG_MS: i64 = 60 * 60_000;
/// The pin's cold limit when the cache life is not known.
pub const COLD_UNKNOWN_MS: i64 = 270_000;

/// How long the provider keeps an unused prompt cache: Anthropic 5 minutes, Responses an hour;
/// 0: not known (Chat and a plugin's wire).
pub fn cache_life_ms(wire: Wire) i64 {
    return switch (wire) {
        .anthropic => 5 * 60_000,
        .responses => CACHE_LIFE_LONG_MS,
        .chat, .custom => 0,
    };
}

/// The pin finds the cache cold: the last use (`used_ms`, 0: none) is older than 9/10 of the
/// cache life (`life_ms`, 0: not known, then COLD_UNKNOWN_MS).
pub fn pin_cold(now_ms: i64, used_ms: i64, life_ms: i64) bool {
    if (used_ms <= 0) return false;
    const limit = if (life_ms > 0) @divTrunc(life_ms * 9, 10) else COLD_UNKNOWN_MS;
    return now_ms - used_ms > limit;
}

/// The cache life passed since the last use: the next request writes the whole cache again.
/// The `gapWrites` of the run count such requests that wrote the cache.
pub fn gap_cold(now_ms: i64, used_ms: i64, life_ms: i64) bool {
    return used_ms > 0 and life_ms > 0 and now_ms - used_ms > life_ms;
}

pub const State = enum { unknown, stable, changed, reset };
pub const Change = enum { system, tools, history };

/// What differs from the agent's previous request.
pub const Delta = bitpack struct(u8) {
    base: bool = false,
    ttl: bool = false,
    system: bool = false,
    tools: bool = false,
    history: bool = false,
    _: u3 = 0,
};

/// The previous request's digests, kept across runs. `base`: the identity without the cache
/// life and the run's fold and rewind counts (they restart with each run).
pub const Seen = struct {
    ready: bool = false,
    base: u64 = 0,
    prefix: u64 = 0,
    system: u64 = 0,
    tools: u64 = 0,
    messages: u64 = 0,
    ttl: bool = false,
};

/// The most providers the usage list keeps; more count as overflow.
pub const PROVIDERS_MAX = 8;
pub const PROVIDER_NAME_BYTES_MAX = 64;

const Field = enum { input, output, cache_read, cache_write };

const FIELD_NAMES = std.enums.EnumArray(Field, []const u8).init(.{
    .input = "uncachedInput",
    .output = "output",
    .cache_read = "cacheRead",
    .cache_write = "cacheWrite",
});

const WIRE_NAMES = std.enums.EnumArray(Wire, []const u8).init(.{
    .anthropic = "Anthropic",
    .chat = "Openai",
    .responses = "Responses",
    .custom = "Custom",
});

pub const Provider = struct {
    name_buffer: [PROVIDER_NAME_BYTES_MAX]u8 = undefined,
    name_len: u8 = 0,
    wire: Wire = .anthropic,
    attempts: u32 = 0,
    tokens: std.enums.EnumArray(Field, u64) = .initFill(0),
    reported: std.enums.EnumArray(Field, u32) = .initFill(0),

    fn name(provider: *const Provider) []const u8 {
        return provider.name_buffer[0..provider.name_len];
    }
};

/// One request as the digests see it.
pub const Observed = struct {
    provider: []const u8,
    wire: Wire,
    session: []const u8,
    request: *const types.Request,
    /// The messages of the reusable history: the request's messages without the request-only
    /// tail (a continuation reminder).
    messages: []const types.Message,
    /// The run's folds and rewinds.
    generation: [2]u32,
};

/// The cache diagnostics of one run.
pub const Diagnostics = struct {
    counts: std.enums.EnumArray(State, u32) = .initFill(0),
    ready: bool = false,
    identity: u64 = 0,
    prefix: u64 = 0,
    system: u64 = 0,
    tools: u64 = 0,
    messages: u64 = 0,
    changes: std.enums.EnumArray(Change, u32) = .initFill(0),
    /// The last observe against the agent's previous request (empty: none or not known).
    delta: Delta = .{},
    /// Per request, why its prefix changed.
    causes: std.enums.EnumArray(Cause, u32) = .initFill(0),
    providers: [PROVIDERS_MAX]Provider = undefined,
    provider_count: u8 = 0,
    overflow: u32 = 0,

    /// Digests `observed`, counts its state against the run's previous request and sets
    /// `delta` against `last` (the agent's previous request), which then becomes this one.
    pub fn observe(d: *Diagnostics, observed: Observed, last: *Seen) State {
        const request = observed.request;
        assert(observed.messages.len <= request.messages.len);
        var base = field(0, observed.provider);
        base = field(base, request.model);
        base = field(base, request.cache_key);
        base = field(base, observed.session);
        base = field(base, @tagName(request.thinking));
        base = field(base, if (request.effort) |effort| @tagName(effort) else "");
        base = scalar(base, @backingInt(observed.wire));
        var identity = scalar(base, @intFromBool(request.cache_long));
        for (observed.generation) |count| identity = scalar(identity, count);
        const system = field(field(0, request.system.head), request.system.tail);
        var tools = scalar(0, request.tools.len);
        for (request.tools) |tool| {
            tools = field(field(field(tools, tool.name), tool.description), tool.schema);
        }
        const messages = observed.messages;
        // The history digest is apart from the system text and the tools, for the cause.
        var history: u64 = 0;
        var previous: u64 = 0;
        var last_previous: u64 = 0;
        for (messages, 1..) |message, count| {
            history = message_digest(history, message, observed.wire);
            if (count == d.messages) previous = history;
            if (count == last.messages) last_previous = history;
        }
        var state: State = .unknown;
        if (d.ready) {
            if (identity != d.identity) {
                state = .reset;
            } else {
                state = .stable;
                if (system != d.system) {
                    d.changes.getPtr(.system).* += 1;
                    state = .changed;
                }
                if (tools != d.tools) {
                    d.changes.getPtr(.tools).* += 1;
                    state = .changed;
                }
                if (messages.len < d.messages or previous != d.prefix) {
                    d.changes.getPtr(.history).* += 1;
                    state = .changed;
                }
            }
        }
        d.counts.getPtr(state).* += 1;
        d.ready = true;
        d.identity = identity;
        d.prefix = history;
        d.messages = messages.len;
        d.system = system;
        d.tools = tools;
        d.delta = .{};
        if (last.ready) d.delta = .{
            .base = last.base != base,
            .ttl = last.ttl != request.cache_long,
            .system = last.system != system,
            .tools = last.tools != tools,
            .history = messages.len < last.messages or last_previous != last.prefix,
        };
        last.* = .{
            .ready = true,
            .base = base,
            .prefix = history,
            .system = system,
            .tools = tools,
            .messages = messages.len,
            .ttl = request.cache_long,
        };
        return state;
    }

    /// The usage of one finished attempt: counted once per attempt, per provider and wire.
    pub fn report(d: *Diagnostics, provider_name: []const u8, wire: Wire, usage: types.Usage) void {
        const provider = d.provider_of(provider_name, wire) orelse {
            d.overflow += 1;
            return;
        };
        provider.attempts += 1;
        const values = std.enums.EnumArray(Field, u64).init(.{
            .input = usage.input,
            .output = usage.output,
            .cache_read = usage.cache_read,
            .cache_write = usage.cache_write,
        });
        const reported = std.enums.EnumArray(Field, bool).init(.{
            .input = usage.reported.input,
            .output = usage.reported.output,
            .cache_read = usage.reported.cache_read,
            .cache_write = usage.reported.cache_write,
        });
        for (std.enums.values(Field)) |key| {
            if (!reported.get(key)) continue;
            provider.tokens.getPtr(key).* += values.get(key);
            provider.reported.getPtr(key).* += 1;
        }
    }

    fn provider_of(d: *Diagnostics, provider_name: []const u8, wire: Wire) ?*Provider {
        if (provider_name.len == 0 or provider_name.len > PROVIDER_NAME_BYTES_MAX) return null;
        for (d.providers[0..d.provider_count]) |*entry| {
            if (entry.wire == wire and std.mem.eql(u8, entry.name(), provider_name)) return entry;
        }
        if (d.provider_count == PROVIDERS_MAX) return null;
        const entry = &d.providers[d.provider_count];
        entry.* = .{ .name_len = @intCast(provider_name.len), .wire = wire };
        @memcpy(entry.name_buffer[0..provider_name.len], provider_name);
        d.provider_count += 1;
        return entry;
    }

    /// The `cacheDiagnostics` object.
    pub fn write(d: *const Diagnostics, w: *Writer) Writer.Error!void {
        try w.print("{{\"scope\":\"logical_history_prefix\",\"unknown\":{d},\"stable\":{d}," ++
            "\"changed\":{d},\"reset\":{d},\"systemChanges\":{d},\"toolChanges\":{d}," ++
            "\"historyChanges\":{d},\"usageOverflow\":{d},\"usage\":[", .{
            d.counts.get(.unknown),
            d.counts.get(.stable),
            d.counts.get(.changed),
            d.counts.get(.reset),
            d.changes.get(.system),
            d.changes.get(.tools),
            d.changes.get(.history),
            d.overflow,
        });
        for (d.providers[0..d.provider_count], 0..) |*provider, index| {
            if (index > 0) try w.writeByte(',');
            try w.writeAll("{\"provider\":");
            try codec.write_string(w, provider.name());
            try w.print(",\"wire\":\"{s}\",\"attempts\":{d}", .{
                WIRE_NAMES.get(provider.wire),
                provider.attempts,
            });
            for (std.enums.values(Field)) |key| {
                const field_name = FIELD_NAMES.get(key);
                try w.print(",\"{s}\":", .{field_name});
                if (provider.reported.get(key) == 0) {
                    try w.writeAll("null");
                } else {
                    try w.print("{d}", .{provider.tokens.get(key)});
                }
                try w.print(",\"{s}Reported\":{d}", .{ field_name, provider.reported.get(key) });
            }
            try w.writeByte('}');
        }
        try w.writeAll("],\"causes\":{");
        var written: u32 = 0;
        for (std.enums.values(Cause)) |cause| {
            const count = d.causes.get(cause);
            if (cause == .none or count == 0) continue;
            if (written > 0) try w.writeByte(',');
            try w.print("\"{s}\":{d}", .{ cause.name(), count });
            written += 1;
        }
        try w.writeAll("}}");
    }
};

/// Why this request's cached prefix changed, after `observe`: `delta` is what differs from the
/// agent's previous request (`known` false: none in this process), `pin` what the prefix pin
/// did. New and a cold clock first; then the identity (a model switch, else the key), the cache
/// life, the system text or the catalog (the pin's part when it adopted for it), the history
/// (a fold or a rewind when the pin saw one). An adoption that changed nothing is no cause.
pub fn cause_of(
    pin: PinFacts,
    delta: Delta,
    known: bool,
    request: *const types.Request,
) Why {
    const adopted = pin.adopted;
    if (adopted == .new) return .{ .cause = .new };
    if (pin.cold) return .{ .cause = .cold };
    if (!known) {
        if (adopted) |why| switch (why) {
            .tools, .user, .model => return pin.cause,
            .new, .rewrite, .cold => {},
        };
        return .{};
    }
    if (delta.base) return .{ .cause = if (adopted == .model) .model else .key };
    if (delta.ttl) return .{ .cause = .ttl };
    if (delta.system or delta.tools) {
        if (adopted == .user or adopted == .tools) return pin.cause;
        if (delta.tools) return .{ .cause = .tools, .bytes = catalog_bytes(request.tools) };
        return .{
            .cause = .system,
            .bytes = request.system.head.len + request.system.tail.len,
        };
    }
    if (delta.history) return if (adopted == .rewrite) pin.cause else .{ .cause = .history };
    return .{};
}

/// The catalog's size as the pin compares it: names, descriptions and schemas in bytes.
pub fn catalog_bytes(tools: []const types.ToolSchema) u64 {
    var total: u64 = 0;
    for (tools) |tool| total += tool.name.len + tool.description.len + tool.schema.len;
    return total;
}

/// A seeded hash of `n`: framed values keep field bounds, kinds and empty fields apart.
pub fn scalar(seed: u64, n: u64) u64 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, n, .little);
    return XxHash3.hash(seed, &bytes);
}

/// A seeded hash of `text`, framed by its length.
pub fn field(seed: u64, text: []const u8) u64 {
    const framed = scalar(seed, text.len);
    if (text.len == 0) return framed;
    return XxHash3.hash(framed, text);
}

fn message_digest(seed: u64, message: types.Message, wire: Wire) u64 {
    var h = scalar(seed, @backingInt(message.role));
    if (wire == .anthropic) h = scalar(h, @intFromBool(message.cache));
    h = scalar(h, @intFromBool(message.mid_system));
    h = scalar(h, message.blocks.len);
    for (message.blocks) |block| h = block_digest(h, block.wire_text());
    return h;
}

fn block_digest(seed: u64, block: types.Block) u64 {
    const h = scalar(seed, @backingInt(std.meta.activeTag(block)));
    return switch (block) {
        .text => |text| field(h, text),
        .skill_text => |skill| field(h, skill.text),
        .thinking => |thinking| field(field(h, thinking.text), thinking.signature),
        .redacted_thinking => |data| field(h, data),
        .tool_call => |call| field(field(field(h, call.id), call.name), call.args_json),
        .tool_result => |result| result: {
            var r = scalar(field(h, result.call_id), @intFromBool(result.is_error));
            r = scalar(r, result.parts.len);
            for (result.parts) |part| switch (part) {
                .text => |text| r = field(scalar(r, 0), text),
                .image => |image| {
                    var ir = field(field(scalar(r, 1), image.media_type), image.data);
                    if (image.label.len > 0) ir = field(ir, image.label);
                    r = ir;
                },
            };
            break :result r;
        },
        .image => |image| blk: {
            var ih = field(field(h, image.media_type), image.data);
            if (image.label.len > 0) ih = field(ih, image.label);
            break :blk ih;
        },
        .tool_addition => |tool| field(field(field(h, tool.name), tool.description), tool.schema),
        .tool_removal => |name| field(h, name),
        .compaction => |comp| field(field(h, comp.content), comp.signature),
    };
}

const testing = std.testing;

fn test_request(messages: []const types.Message, tools: []const types.ToolSchema) types.Request {
    return .{
        .model = "m",
        .system = .{ .head = "head", .tail = "tail" },
        .messages = messages,
        .tools = tools,
        .cache_key = "s1",
    };
}

test "cache watch: the states of a run, the changes and the delta across runs" {
    const tools = [_]types.ToolSchema{.{ .name = "read", .description = "d", .schema = "{}" }};
    const one = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = "a" }} }};
    const two = one ++ [_]types.Message{.{ .role = .assistant, .blocks = &.{.{ .text = "b" }} }};
    var last: Seen = .{};
    var d: Diagnostics = .{};
    var request = test_request(&one, &tools);
    const observed: Observed = .{
        .provider = "anthropic",
        .wire = .anthropic,
        .session = "s1",
        .request = &request,
        .messages = &one,
        .generation = .{ 0, 0 },
    };
    try testing.expectEqual(State.unknown, d.observe(observed, &last));
    try testing.expectEqual(Delta{}, d.delta);
    // The history grows: stable, and no delta.
    request = test_request(&two, &tools);
    var grown = observed;
    grown.messages = &two;
    try testing.expectEqual(State.stable, d.observe(grown, &last));
    try testing.expectEqual(Delta{}, d.delta);
    // The system text changes: changed, and the system delta.
    request.system.tail = "tail 2";
    try testing.expectEqual(State.changed, d.observe(grown, &last));
    try testing.expectEqual(Delta{ .system = true }, d.delta);
    try testing.expectEqual(@as(u32, 1), d.changes.get(.system));
    // A shorter history: a history change.
    request.messages = &one;
    var cut = observed;
    cut.messages = &one;
    try testing.expectEqual(State.changed, d.observe(cut, &last));
    try testing.expectEqual(Delta{ .history = true }, d.delta);
    // The one-hour cache: a reset, and the ttl delta.
    request.cache_long = true;
    try testing.expectEqual(State.reset, d.observe(cut, &last));
    try testing.expectEqual(Delta{ .ttl = true }, d.delta);
    // A new run: its first request is unknown, the delta against the last one stays known.
    var next: Diagnostics = .{};
    request.model = "other";
    try testing.expectEqual(State.unknown, next.observe(cut, &last));
    try testing.expectEqual(Delta{ .base = true }, next.delta);
}

test "cache watch: the cause of each case" {
    const tools = [_]types.ToolSchema{.{ .name = "read", .description = "dd", .schema = "{}" }};
    const request = test_request(&.{}, &tools);
    const keep: PinFacts = .{};
    const new: PinFacts = .{ .adopted = .new };
    try testing.expectEqual(Why{ .cause = .new }, cause_of(new, .{}, true, &request));
    const cold: PinFacts = .{ .cold = true };
    try testing.expectEqual(Why{ .cause = .cold }, cause_of(cold, .{}, true, &request));
    // Not known: only a tools, user or model adoption names a cause.
    const skills: PinFacts = .{ .adopted = .user, .cause = .{ .cause = .skills, .bytes = 9 } };
    try testing.expectEqual(skills.cause, cause_of(skills, .{}, false, &request));
    try testing.expectEqual(Why{}, cause_of(.{ .adopted = .rewrite }, .{}, false, &request));
    try testing.expectEqual(Why{ .cause = .model }, cause_of(
        .{ .adopted = .model },
        .{ .base = true },
        true,
        &request,
    ));
    const base: Delta = .{ .base = true };
    try testing.expectEqual(Why{ .cause = .key }, cause_of(keep, base, true, &request));
    const ttl: Delta = .{ .ttl = true };
    try testing.expectEqual(Why{ .cause = .ttl }, cause_of(keep, ttl, true, &request));
    try testing.expectEqual(skills.cause, cause_of(skills, .{ .system = true }, true, &request));
    try testing.expectEqual(
        Why{ .cause = .tools, .bytes = 8 },
        cause_of(keep, .{ .tools = true }, true, &request),
    );
    try testing.expectEqual(
        Why{ .cause = .system, .bytes = 8 },
        cause_of(keep, .{ .system = true }, true, &request),
    );
    const fold: PinFacts = .{ .adopted = .rewrite, .cause = .{ .cause = .fold, .bytes = 40 } };
    try testing.expectEqual(fold.cause, cause_of(fold, .{ .history = true }, true, &request));
    try testing.expectEqual(
        Why{ .cause = .history },
        cause_of(keep, .{ .history = true }, true, &request),
    );
    try testing.expectEqual(Why{}, cause_of(keep, .{}, true, &request));
    try testing.expectEqualStrings("", Cause.none.name());
    try testing.expect(!pin_cold(1_000, 0, 300_000));
    try testing.expect(!pin_cold(271_000, 1_000, 300_000));
    try testing.expect(pin_cold(271_001, 1_000, 300_000));
    try testing.expect(pin_cold(271_001, 1_000, 0));
    try testing.expect(!gap_cold(301_000, 1_000, 300_000));
    try testing.expect(gap_cold(301_001, 1_000, 300_000));
    try testing.expect(!gap_cold(9_000_000, 1_000, 0));
    try testing.expectEqualStrings("instructions", Cause.instructions.name());
}

test "cache watch: the diagnostics object, with the usage per provider and the causes" {
    var d: Diagnostics = .{};
    d.counts.getPtr(.unknown).* = 1;
    d.counts.getPtr(.stable).* = 2;
    d.report("anthropic", .anthropic, .{
        .input = 10,
        .cache_read = 90,
        .reported = .{ .input = true, .cache_read = true },
    });
    d.report("anthropic", .anthropic, .{ .input = 5, .reported = .{ .input = true } });
    d.report("", .chat, .{});
    d.causes.getPtr(.new).* = 1;
    d.causes.getPtr(.none).* = 2;
    var buffer: [1024]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try d.write(&w);
    try testing.expectEqualStrings(
        "{\"scope\":\"logical_history_prefix\",\"unknown\":1,\"stable\":2,\"changed\":0," ++
            "\"reset\":0,\"systemChanges\":0,\"toolChanges\":0,\"historyChanges\":0," ++
            "\"usageOverflow\":1,\"usage\":[{\"provider\":\"anthropic\",\"wire\":\"Anthropic\"," ++
            "\"attempts\":2,\"uncachedInput\":15,\"uncachedInputReported\":2,\"output\":null," ++
            "\"outputReported\":0,\"cacheRead\":90,\"cacheReadReported\":1," ++
            "\"cacheWrite\":null,\"cacheWriteReported\":0}],\"causes\":{\"new\":1}}",
        w.buffered(),
    );
}
