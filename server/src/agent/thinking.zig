//! The `thinking` setting on each provider: adaptive (the model decides), off, or an effort
//! level. A request carries it as its thinking mode and its effort; each wire writes them in
//! its own form (Anthropic's adaptive block with `output_config.effort` or a thinking budget,
//! the Responses `reasoning.effort`, the chat `reasoning_effort`, GLM's enabled or disabled).
//! A level the model does not offer goes out as adaptive. Off and a level the model does not
//! offer never escalate (effort_escalate.zig): the request keeps what the level sends.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const descriptor_module = @import("../providers/descriptor.zig");
const anthropic = @import("../providers/anthropic.zig");
const effort_escalate = @import("effort_escalate.zig");

const Effort = types.Effort;
const Descriptor = descriptor_module.Descriptor;

/// The setting's values; text becomes a level only in the settings layer.
pub const Level = enum(u8) {
    adaptive,
    off,
    low,
    medium,
    high,
    xhigh,

    pub fn parse(text: []const u8) ?Level {
        const aliases = std.StaticStringMap(Level).initComptime(.{
            .{ "minimal", .low },
            .{ "max", .xhigh },
        });
        return aliases.get(text) orelse std.meta.stringToEnum(Level, text);
    }
};

/// The request's part of a level.
pub const Sent = struct {
    thinking: types.ThinkingMode = .adaptive,
    /// Null: the provider's default effort.
    effort: ?Effort = null,
    /// A structured failure may send one level above `effort`. False for off and for a level
    /// the model does not offer.
    escalates: bool = true,
};

/// The effort the provider uses when a request sends none, and the model's highest.
pub const Range = struct { default: Effort, highest: Effort };

/// The effort levels of this model; null when it takes none.
pub fn effort_range(descriptor: *const Descriptor, model: []const u8) ?Range {
    if (!descriptor.flags.effort_levels) return null;
    return switch (descriptor.wire) {
        .anthropic => .{
            .default = anthropic.effort_default(model),
            .highest = anthropic.effort_highest(model),
        },
        .responses => .{ .default = .medium, .highest = .xhigh },
        .chat => .{ .default = .medium, .highest = .high },
        // A plugin's wire: its effort levels are not known.
        .custom => null,
    };
}

/// Only Anthropic and GLM turn thinking off; another provider's reasoning models always think.
fn takes_off(descriptor: *const Descriptor) bool {
    return descriptor.wire == .anthropic or descriptor.quirks.glm;
}

/// What a request sends for `level` on this model.
pub fn sent(descriptor: *const Descriptor, model: []const u8, level: Level) Sent {
    const effort: Effort = switch (level) {
        .adaptive => return .{},
        .off => return if (takes_off(descriptor))
            .{ .thinking = .off, .escalates = false }
        else
            .{ .escalates = false },
        .low => .low,
        .medium => .medium,
        .high => .high,
        .xhigh => .xhigh,
    };
    const range = effort_range(descriptor, model) orelse return .{ .escalates = false };
    if (@backingInt(effort) > @backingInt(range.highest)) return .{ .escalates = false };
    const out: Sent = .{ .effort = effort };
    assert(out.thinking == .adaptive);
    return out;
}

/// The effort a request sends for `level`: the level's own, or one above it after a structured
/// failure (`state`) when the level escalates.
pub fn request_effort(
    descriptor: *const Descriptor,
    model: []const u8,
    level: Level,
    state: *effort_escalate.State,
) ?Effort {
    const out = sent(descriptor, model, level);
    if (!out.escalates) return out.effort;
    assert(out.thinking == .adaptive);
    return state.request_effort(descriptor, model, out.effort);
}

const testing = std.testing;
const RESPONSES = &descriptor_module.test_chatgpt_direct;

fn sent_by(id: []const u8, model: []const u8, level: Level) Sent {
    const found = descriptor_module.find(id) orelse unreachable;
    return sent(found, model, level);
}

test "thinking: each provider gets the level in the form it takes" {
    // Adaptive: the model decides, no effort.
    try testing.expectEqual(Sent{}, sent_by("anthropic", "claude-opus-5-5", .adaptive));
    // Anthropic: off, and every level up to the model's highest; a 4.6 model stops at high.
    try testing.expectEqual(
        Sent{ .thinking = .off, .escalates = false },
        sent_by("anthropic", "claude-opus-5-5", .off),
    );
    try testing.expectEqual(
        Sent{ .effort = .xhigh },
        sent_by("anthropic", "claude-opus-5-5", .xhigh),
    );
    try testing.expectEqual(Sent{ .effort = .low }, sent_by("anthropic", "claude-haiku-4-5", .low));
    try testing.expectEqual(
        Sent{ .escalates = false },
        sent_by("anthropic", "claude-opus-4-6", .xhigh),
    );
    try testing.expectEqual(
        Sent{ .effort = .high },
        sent_by("anthropic", "claude-opus-4-6", .high),
    );
    // Responses: every level; off is not offered.
    try testing.expectEqual(Sent{ .effort = .xhigh }, sent(RESPONSES, "gpt-6", .xhigh));
    try testing.expectEqual(Sent{ .escalates = false }, sent(RESPONSES, "gpt-6", .off));
    // Chat: up to high.
    try testing.expectEqual(Sent{ .effort = .high }, sent_by("openai", "gpt-4.1", .high));
    try testing.expectEqual(Sent{ .escalates = false }, sent_by("openai", "gpt-4.1", .xhigh));
    // GLM: off or on, no effort levels.
    try testing.expectEqual(
        Sent{ .thinking = .off, .escalates = false },
        sent_by("zai", "glm-5", .off),
    );
    try testing.expectEqual(Sent{ .escalates = false }, sent_by("zai", "glm-5", .high));
    // A plugin's custom wire: adaptive only.
    var custom = descriptor_module.test_chatgpt_direct;
    custom.wire = .custom;
    try testing.expectEqual(Sent{ .escalates = false }, sent(&custom, "m", .low));
    try testing.expectEqual(Sent{ .escalates = false }, sent(&custom, "m", .off));
}

fn effort_after_failure(descriptor: *const Descriptor, model: []const u8, level: Level) ?Effort {
    var state: effort_escalate.State = .init(.force);
    state.after(.failed);
    return request_effort(descriptor, model, level, &state);
}

test "thinking: off and a level above the model's highest keep what they send after a failure" {
    const chat = descriptor_module.find("openai").?;
    const messages = descriptor_module.find("anthropic").?;
    // Off on a provider that cannot turn thinking off: adaptive, never the default's level up.
    try testing.expectEqual(null, effort_after_failure(RESPONSES, "gpt-6", .off));
    try testing.expectEqual(null, effort_after_failure(chat, "gpt-4.1", .off));
    // Off where it turns thinking off: no effort.
    try testing.expectEqual(null, effort_after_failure(messages, "claude-opus-5-5", .off));
    // A level above the model's highest: adaptive, and it stays there.
    try testing.expectEqual(null, effort_after_failure(chat, "gpt-4.1", .xhigh));
    try testing.expectEqual(null, effort_after_failure(messages, "claude-opus-4-6", .xhigh));
    // Adaptive escalates from the provider's default; an offered level from itself.
    try testing.expectEqual(.high, effort_after_failure(RESPONSES, "gpt-6", .adaptive));
    try testing.expectEqual(.medium, effort_after_failure(RESPONSES, "gpt-6", .low));
    try testing.expectEqual(.high, effort_after_failure(chat, "gpt-4.1", .medium));
}
