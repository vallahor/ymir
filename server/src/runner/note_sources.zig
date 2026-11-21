//! The note sources of a runner's agent: the project hints of the launch folder and the lesson
//! hint of the project's lessons. The other slots give none.

const std = @import("std");
const Allocator = std.mem.Allocator;
const notes = @import("../agent/notes.zig");
const project_notes = @import("../harness/project_notes.zig");
const lesson_hints = @import("../lessons/hints.zig");

/// Must not move after `sources`: the agent points at it.
pub const NoteSources = struct {
    project_hints: project_notes.Source,
    lesson_hints: lesson_hints.Hints,

    const VTABLE: notes.Sources.VTable = .{
        .nav = notes.Sources.none.vtable.nav,
        .lesson = lesson,
        .project = project,
        .live_children = notes.Sources.none.vtable.live_children,
        .status = notes.Sources.none.vtable.status,
        .focus = notes.Sources.none.vtable.focus,
    };

    pub fn deinit(note_sources: *NoteSources) void {
        note_sources.lesson_hints.deinit();
    }

    pub fn sources(note_sources: *NoteSources) notes.Sources {
        return .{ .context = note_sources, .vtable = &VTABLE };
    }

    fn from(context: *anyopaque) *NoteSources {
        return @ptrCast(@alignCast(context));
    }

    fn lesson(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
        return from(context).lesson_hints.hint(arena, call.name, call.args_json, call.text, call.is_error);
    }

    fn project(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
        const source = from(context).project_hints.sources();
        return source.vtable.project(source.context, arena, call);
    }
};
