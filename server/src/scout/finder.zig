//! The definition finder seam: scout asks one `Finder` for the definitions and the references
//! of a file. The line finder (line_finder.zig) reads lines; a syntax tree finder can take its
//! place behind the same interface, and the line finder stays as the fallback for files that
//! have no grammar.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// What a definition is; shown by its tag name.
pub const DefKind = enum { function, method, procedure, type, class, constant, @"test", module, macro, heading };

/// One definition: its name, its kind and its lines (from 1).
pub const Def = struct {
    name: []const u8,
    kind: DefKind,
    first: u32,
    last: u32,
};

pub const RefKind = enum { call, ref, comment };

/// One use of a name: its line (from 1) and how it is used.
pub const Ref = struct {
    line: u32,
    kind: RefKind,
};

pub const Finder = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The definitions of the file, in line order; null when the finder does not know the
        /// file's language.
        defs: *const fn (context: *anyopaque, arena: Allocator, path: []const u8, data: []const u8) Allocator.Error!?[]const Def,
        /// The uses of `name` in the file, in line order, its definition lines left out; null
        /// when the finder does not know the file's language.
        refs: *const fn (context: *anyopaque, arena: Allocator, path: []const u8, data: []const u8, name: []const u8) Allocator.Error!?[]const Ref,
    };

    pub fn defs(finder: Finder, arena: Allocator, path: []const u8, data: []const u8) Allocator.Error!?[]const Def {
        return finder.vtable.defs(finder.context, arena, path, data);
    }

    pub fn refs(finder: Finder, arena: Allocator, path: []const u8, data: []const u8, name: []const u8) Allocator.Error!?[]const Ref {
        return finder.vtable.refs(finder.context, arena, path, data, name);
    }
};

/// The innermost definition that holds `line`, or null.
pub fn enclosing(defs: []const Def, line: u32) ?Def {
    var found: ?Def = null;
    for (defs) |d| {
        if (d.first > line or line > d.last) continue;
        if (found) |f| {
            if (d.first >= f.first and d.last <= f.last) found = d;
        } else found = d;
    }
    return found;
}
