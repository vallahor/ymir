//! Plan popup text: a step's row suffix and its hover card. The popup itself needs plans on
//! the wire (plan/read is not a wire method yet), so only the text is here.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// The tag names are the texts the hover card shows.
pub const StepState = enum(u8) { todo, active, done, skipped, blocked };

pub const Criterion = struct {
    text: []const u8,
    checked: bool = false,
    pass: bool = false,
};

pub const Step = struct {
    n: u32,
    title: []const u8,
    state: StepState = .todo,
    who: []const u8 = "",
    skills: []const []const u8 = &.{},
    summary: []const u8 = "",
    brief: []const u8 = "",
    accept: []const Criterion = &.{},
};

pub const Error = Allocator.Error;
/// A step's skills on its row, compact: " · skills: a, b"; "" when it has none.
pub fn skills_text(gpa: Allocator, step: Step) Error![]u8 {
    if (step.skills.len == 0) return gpa.dupe(u8, "");
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    write_skills(&out.writer, " · skills: ", step.skills) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

/// The hover card of a step: number, title, state, owner, skills, summary, brief, criteria.
pub fn step_tip(gpa: Allocator, step: Step) Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    write_tip(&out.writer, step) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn write_skills(w: *Writer, prefix: []const u8, skills: []const []const u8) Writer.Error!void {
    try w.writeAll(prefix);
    for (skills, 0..) |skill, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(skill);
    }
}

fn write_tip(w: *Writer, step: Step) Writer.Error!void {
    try w.print("{d}. {s}\n{t}", .{ step.n, step.title, step.state });
    if (step.who.len > 0) try w.print(" · {s}", .{step.who});
    if (step.skills.len > 0) try write_skills(w, "\nSkills: ", step.skills);
    if (step.summary.len > 0) try w.print("\n{s}", .{step.summary});
    if (step.brief.len > 0) try w.print("\n{s}", .{step.brief});
    for (step.accept) |criterion| {
        const mark = if (!criterion.checked) "[ ]" else if (criterion.pass) "[x]" else "[!]";
        try w.print("\n{s} {s}", .{ mark, criterion.text });
    }
}
