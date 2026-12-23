//! What the pages can ask of the outside: a store of notes that answers later, by ticket.
const std = @import("std");
const route = @import("../route.zig");
const Services = @This();

pub const NoteId = enum(u32) { _ };
pub const NoteText = route.Text(256);
pub const Row = struct { id: NoteId, title: NoteText };
pub const Call = struct {
    ticket: route.Ticket = .none,
    note: ?NoteId = null,
    answered: bool = false,
};
pub const CALLS_MAX = 8;
pub const NOTES_MAX = 16;

calls: [CALLS_MAX]Call = @splat(.{}),
notes: [NOTES_MAX]NoteText = @splat(.{}),
count: u32 = 0,
revision: u32 = 0,
canceled: u32 = 0,
started: u32 = 0,
offline: bool = false,

pub fn add(services: *Services, text: []const u8) error{ TextTooLong, TooManyNotes }!NoteId {
    if (services.count == NOTES_MAX) return error.TooManyNotes;
    try services.notes[services.count].set(text);
    services.count += 1;
    services.revision += 1;
    return @fromBackingInt(services.count - 1);
}

pub fn save(services: *Services, id: NoteId, text: NoteText) void {
    services.notes[@backingInt(id)] = text;
    services.revision += 1;
}

pub fn ask_list(services: *Services, ticket: route.Ticket) void {
    services.ask(ticket, null);
}

pub fn ask_note(services: *Services, ticket: route.Ticket, id: NoteId) void {
    services.ask(ticket, id);
}

fn ask(services: *Services, ticket: route.Ticket, note: ?NoteId) void {
    services.started += 1;
    for (&services.calls) |*call| if (call.ticket == .none) {
        call.* = .{ .ticket = ticket, .note = note };
        return;
    };
    // No free call: `take` finds no ticket and answers `Failed`.
}

/// The outside answers all calls.
pub fn answer(services: *Services) void {
    for (&services.calls) |*call| call.answered = call.ticket != .none;
}

pub fn cancel(services: *Services, ticket: route.Ticket) void {
    services.canceled += 1;
    for (&services.calls) |*call| if (call.ticket == ticket) {
        call.* = .{};
    };
}

fn take(services: *Services, ticket: route.Ticket) route.LoadError!?Call {
    for (&services.calls) |*call| if (call.ticket == ticket) {
        if (!call.answered) return null;
        defer call.* = .{};
        if (services.offline) return error.Offline;
        return call.*;
    };
    return error.Failed;
}

pub fn take_list(
    services: *Services,
    ticket: route.Ticket,
    arena: std.mem.Allocator,
) route.LoadError!?[]const Row {
    _ = try services.take(ticket) orelse return null;
    const rows = try arena.alloc(Row, services.count);
    for (rows, services.notes[0..services.count], 0..) |*row, title, i|
        row.* = .{ .id = @fromBackingInt(@as(u32, @intCast(i))), .title = title };
    return rows;
}

pub fn take_note(
    services: *Services,
    ticket: route.Ticket,
    arena: std.mem.Allocator,
) route.LoadError!?[]const u8 {
    const call = try services.take(ticket) orelse return null;
    const at = @backingInt(call.note orelse return error.Failed);
    if (at >= services.count) return error.NotFound;
    return try arena.dupe(u8, services.notes[at].slice());
}
