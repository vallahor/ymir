//! Test adapter. Both revisions receive identical bytes and lexical paths.
const std = @import("std");
const bash = @import("policy/bash.zig");
const inline_code = @import("policy/inline_code.zig");
const layers = @import("policy/layers.zig");

pub fn inline_denied(arena: std.mem.Allocator, input: []const u8) !bool {
    return try refusal(arena, ".", input) != null;
}

pub fn refusal(arena: std.mem.Allocator, cwd: []const u8, input: []const u8) !?[]const u8 {
    return inline_code.refusal(arena, .{ .io = std.testing.io, .cwd = cwd }, input);
}

pub fn lock(arena: std.mem.Allocator, input: []const u8) !enum { none, parser, sudo, floor } {
    const parsed = try bash.parse(arena, input, .{ .cwd = "/fixture" });
    if (parsed.hard_lock != null) return .parser;
    var policy = try layers.Policy.load(arena, &.{}, .{
        .project = "/fixture",
        .workspace = "/fixture",
        .home = "/home/fixture",
        .tmp = "/scratch",
    });
    defer policy.deinit();
    policy.mode = .full;
    var floor_lock = false;
    for (parsed.actions) |item| {
        const verdict = policy.decide(item);
        if (verdict.decision == .deny and verdict.layer == .floor and
            verdict.lock.len != 0)
        {
            if (std.mem.eql(u8, verdict.lock, "sudo")) return .sudo;
            floor_lock = true;
        }
    }
    return if (floor_lock) .floor else .none;
}

test {
    _ = bash;
    _ = inline_code;
}
