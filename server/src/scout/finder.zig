//! The definition finder seam: scout, read and grep ask one `Finder` for the definitions and
//! the references of a file. The syntax finder (syntax/tree_finder.zig) reads a tree-sitter tree;
//! the line finder (line_finder.zig) reads lines and stays as the fallback for files that have no
//! grammar.

const Finder = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

context: *anyopaque,
vtable: *const VTable,

/// What a definition is; shown by its tag name.
pub const DefKind =
    enum {
        function,
        method,
        procedure,
        type,
        class,
        constant,
        @"test",
        module,
        macro,
        heading,
        @"struct",
        @"enum",
        @"union",
        interface,
        variable,
        section,
    };

/// One definition: its name, its kind and its lines (from 1).
pub const Def = struct {
    name: []const u8,
    kind: DefKind,
    first: u32,
    last: u32,
    depth: u16 = 0,
    parent: []const u8 = "",
    /// The comment lines right above `first` that document it.
    doc: u32 = 0,
    /// Filled by `defs_with_metadata` for prompt source records.
    signature: []const u8 = "",
    label: []const u8 = "",
};

pub const RefKind = enum { call, ref, comment };

/// References one `refs` list keeps at most; a list this long may be cut.
pub const REFS_MAX: u32 = 2_000;

/// One use of a name: its line (from 1) and how it is used.
pub const Ref = struct {
    line: u32,
    kind: RefKind,
};

/// A name explicitly marked as a call by an outline query.
pub const CallRef = struct {
    name: []const u8,
    line: u32,
    byte: u32,
};

pub const VTable = struct {
    /// The definitions of the file, in line order; null when the finder does not know the
    /// file's language.
    defs: *const fn (
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        data: []const u8,
    ) Allocator.Error!?[]const Def,
    /// Definitions with signature and label captured from the same source, if available.
    defs_with_metadata: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        data: []const u8,
    ) Allocator.Error!?[]const Def = null,
    /// The uses of `name` in the file, in line order, its definition lines left out; null
    /// when the finder does not know the file's language.
    refs: *const fn (
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        data: []const u8,
        name: []const u8,
    ) Allocator.Error!?[]const Ref,
    /// One line about the grammar of the file when it could not be used (an install that
    /// failed, a library that did not load), so the line finder answered; null otherwise.
    /// The text lives as long as the finder.
    note: ?*const fn (context: *anyopaque, path: []const u8) ?[]const u8 = null,
    /// The install hint of the file when a known grammar with an outline query reads it and
    /// that grammar is not installed; null otherwise. The text is static.
    missing_install: ?*const fn (context: *anyopaque, path: []const u8) ?[]const u8 = null,
    /// The uses of each of `names`, one list per name in the same order, from one read of
    /// the file; null as `refs`. A finder without it answers name by name.
    refs_many: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        data: []const u8,
        names: []const []const u8,
    ) Allocator.Error!?[]const []const Ref = null,
    /// The id of the grammar that reads the file (`zig`, `json`, a user grammar); null:
    /// the finder guesses from lines.
    language: ?*const fn (context: *anyopaque, path: []const u8) ?[]const u8 = null,
    /// Whether the finder reads the file, judged by its name alone: nothing is installed
    /// or loaded. A finder without it reads every file.
    knows: ?*const fn (context: *anyopaque, path: []const u8) bool = null,
    /// A grammar reads the file and its parse of `data` succeeds. A finder without it
    /// parses no file.
    parses: ?*const fn (context: *anyopaque, path: []const u8, data: []const u8) bool = null,
    calls: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        data: []const u8,
    ) Allocator.Error!?[]const CallRef = null,
};

/// Calls in source order; null when no outline query supplies call captures.
pub fn calls(
    finder: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
) Allocator.Error!?[]const CallRef {
    const call_fn = finder.vtable.calls orelse return null;
    return call_fn(finder.context, arena, path, data);
}

pub fn defs(
    finder: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
) Allocator.Error!?[]const Def {
    return finder.vtable.defs(finder.context, arena, path, data);
}

pub fn defs_with_metadata(
    finder: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
) Allocator.Error!?[]const Def {
    const find = finder.vtable.defs_with_metadata orelse finder.vtable.defs;
    return find(finder.context, arena, path, data);
}

pub fn refs(
    finder: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
    name: []const u8,
) Allocator.Error!?[]const Ref {
    return finder.vtable.refs(finder.context, arena, path, data, name);
}

pub fn note(finder: Finder, path: []const u8) ?[]const u8 {
    const note_fn = finder.vtable.note orelse return null;
    return note_fn(finder.context, path);
}

pub fn missing_install(finder: Finder, path: []const u8) ?[]const u8 {
    const missing_fn = finder.vtable.missing_install orelse return null;
    return missing_fn(finder.context, path);
}

pub fn refs_many(
    finder: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
    names: []const []const u8,
) Allocator.Error!?[]const []const Ref {
    if (finder.vtable.refs_many) |refs_many_fn| return refs_many_fn(
        finder.context,
        arena,
        path,
        data,
        names,
    );
    const out = try arena.alloc([]const Ref, names.len);
    for (names, out) |name, *found| found.* = try finder.refs(
        arena,
        path,
        data,
        name,
    ) orelse return null;
    return out;
}

pub fn language(finder: Finder, path: []const u8) ?[]const u8 {
    const language_fn = finder.vtable.language orelse return null;
    return language_fn(finder.context, path);
}

pub fn knows(finder: Finder, path: []const u8) bool {
    const knows_fn = finder.vtable.knows orelse return true;
    return knows_fn(finder.context, path);
}

pub fn parses(finder: Finder, path: []const u8, data: []const u8) bool {
    const parses_fn = finder.vtable.parses orelse return false;
    return parses_fn(finder.context, path, data);
}

/// The innermost definition that holds `line`, or null.
pub fn enclosing(definitions: []const Def, line: u32) ?Def {
    var found: ?Def = null;
    for (definitions) |d| {
        if (d.first > line or line > d.last) continue;
        if (found) |f| {
            if (d.first >= f.first and d.last <= f.last) found = d;
        } else found = d;
    }
    return found;
}
