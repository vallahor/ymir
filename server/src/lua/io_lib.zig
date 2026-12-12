//! Lua's io library of the script library: the Value glue of the file model in support/io.zig,
//! on the real file system, or through `Io.effects` (codemode). io.popen is there only with the
//! effects: the command runs through the bash tool at once. io.write to stdout goes
//! to the text output by lines (an unfinished line goes out with the next newline or at the end
//! of the run); stderr goes to the console output.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const host = @import("host.zig");
const cm_io = @import("support/io.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;
const FileId = cm_io.FileId;

/// The io library's state in the evaluator.
pub const State = struct {
    core: cm_io.Io = .{},
    /// A file table's id in core, and an id's table.
    ids: std.AutoHashMapUnmanaged(TableId, FileId) = .empty,
    tables: std.ArrayList(TableId) = .empty,
    /// A file's methods: each file table has them as fields.
    methods: TableId = .none,
};

pub fn setup(ev: *Eval) Error!void {
    const st = &ev.io;
    st.methods = try value.new_table(&ev.o, ev.arena, 0, .none);
    const methods = [_]struct { []const u8, value.Builtin }{
        .{ "read", file_read },       .{ "write", file_write }, .{ "lines", file_lines },
        .{ "close", file_close },     .{ "flush", file_flush }, .{ "seek", file_seek },
        .{ "setvbuf", file_setvbuf },
    };
    for (methods) |m| try lib.set_fn(ev, st.methods, m[0], m[1]);
    try cm_io.init(&st.core, ev.arena);
    for (0..st.core.files.items.len) |i| {
        _ = try new_table(ev, @fromBackingInt(@as(u32, @intCast(i))));
    }
    const io = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "io", value.table_value(io));
    const fns = [_]struct { []const u8, value.Builtin }{
        .{ "open", io_open },   .{ "close", io_close },   .{ "read", io_read },
        .{ "write", io_write }, .{ "lines", io_lines },   .{ "type", io_type },
        .{ "input", io_input }, .{ "output", io_output }, .{ "tmpfile", io_tmpfile },
    };
    for (fns) |f| try lib.set_fn(ev, io, f[0], f[1]);
    if (st.core.effects != null) try lib.set_fn(ev, io, "popen", io_popen);
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        io,
        "stdin",
        value.table_value(table_of(ev, st.core.stdin)),
    );
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        io,
        "stdout",
        value.table_value(table_of(ev, st.core.stdout)),
    );
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        io,
        "stderr",
        value.table_value(table_of(ev, st.core.stderr)),
    );
}

/// A fresh table for this slot. An older table cannot refer to the new file.
fn new_table(ev: *Eval, id: FileId) Error!TableId {
    const st = &ev.io;
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    var k = NIL;
    while (value.table_next(&ev.o, st.methods, k)) |n| {
        if (n.k.kind == .nil) break;
        k = n.k;
        try value.raw_set(&ev.o, ev.arena, t, n.k, n.v);
    }
    if (@backingInt(id) == st.tables.items.len) {
        try st.tables.append(ev.arena, t);
    } else st.tables.items[@backingInt(id)] = t;
    try st.ids.put(ev.arena, t, id);
    return t;
}

fn table_of(ev: *Eval, id: FileId) TableId {
    return ev.io.tables.items[@backingInt(id)];
}

fn result_fail(ev: *Eval, fl: cm_io.Fail) Error![]const Value {
    const msg = try value.str_copy(&ev.o, ev.arena, fl.msg);
    return lib.ret3(ev, NIL, msg, value.int_value(fl.errno));
}

/// io_open_file: the file's table, or the failure.
fn open_file(
    ev: *Eval,
    path: []const u8,
    mode: []const u8,
) Error!union(enum) { t: TableId, fail: cm_io.Fail } {
    switch (try cm_io.open_file(&ev.io.core, ev.arena, path, mode)) {
        .fail => |fl| return .{ .fail = fl },
        .file => |id| return .{ .t = try new_table(ev, id) },
    }
}

/// A string argument copied to the arena: the byte store may grow before its last use.
fn check_path(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error![]const u8 {
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return ev.arena.dupe(u8, try lib.check_str(ev, args, i, name, &buf));
}

fn io_open(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_path(ev, args, 0, "open");
    var mode: []const u8 = "r";
    if (lib.arg(args, 1).kind != .nil) mode = try check_path(ev, args, 1, "open");
    if (!cm_io.mode_ok(mode)) return lib.arg_error(ev, 1, "open", "invalid mode");
    if (mode[0] != 'r' or std.mem.findScalar(u8, mode, '+') != null) {
        try eval.check_tainted_args(ev, args);
    }
    switch (try open_file(ev, path, mode)) {
        .fail => |fl| return result_fail(ev, fl),
        .t => |t| return lib.ret1(ev, value.table_value(t)),
    }
}

/// io_file_arg: the file of argument i (a method's self); a closed one fails.
fn file_arg(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error!FileId {
    const v = lib.arg(args, i);
    if (v.kind == .table) {
        if (ev.io.ids.get(v.u.t)) |id| {
            if (table_of(ev, id) != v.u.t or ev.io.core.get(id).closed) return eval.throw_at_caller(
                ev,
                "attempt to use a closed file",
            );
            return id;
        }
    }
    return lib.type_error(ev, args, i, name, "FILE*");
}

/// io_stdout: stdout's text; whole lines go out now, an unfinished one waits (end).
pub fn write_stdout(ev: *Eval, s: []const u8) Error!void {
    const line = &ev.io.core.line;
    const start = line.items.len;
    try line.appendSlice(ev.arena, s);
    // s only: the held line has none
    const nl = std.mem.findScalarLast(u8, s, '\n') orelse return;
    const last = start + nl;
    defer {
        const rest = line.items.len - (last + 1);
        @memmove(line.items[0..rest], line.items[last + 1 ..]);
        line.shrinkRetainingCapacity(rest);
    }
    try host.out(ev, .text, line.items[0..last]);
}

/// io_write_to: g_write of args[from..] to the file id; self is what a success returns.
fn write_to(
    ev: *Eval,
    id: FileId,
    self: Value,
    args: []const Value,
    from: usize,
    name: []const u8,
) Error![]const Value {
    if (cm_io.writable(ev.io.core.get(id))) |fl| return result_fail(ev, fl);
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    for (from..args.len) |i| {
        const v = args[i];
        const s = switch (v.kind) {
            .string => value.as_str(&ev.o, v),
            .int, .float => value.basic_tostring(&ev.o, &buf, v),
            else => return lib.type_error(ev, args, i, name, "string"),
        };
        const f = ev.io.core.get(id);
        switch (f.kind) {
            .stdout => try write_stdout(ev, s),
            .stderr => try host.out(
                ev,
                .console,
                if (std.mem.endsWith(u8, s, "\n")) s[0 .. s.len - 1] else s,
            ),
            .disk => {
                try eval.check_tainted_args(ev, &.{v});
                if (try cm_io.write_disk(&ev.io.core, f, s)) |fl| {
                    return result_fail(ev, fl);
                }
            },
            .stdin, .pipe => unreachable,
        }
    }
    return lib.ret1(ev, self);
}

fn file_write(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const id = try file_arg(ev, args, 0, "write");
    return write_to(ev, id, args[0], args, 1, "write");
}

fn io_write(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const id = ev.io.core.output;
    if (ev.io.core.get(id).closed) return eval.throw_at_caller(ev, "default output file is closed");
    return write_to(ev, id, value.table_value(table_of(ev, id)), args, 0, "write");
}

/// io_read_from: g_read of the formats in args[from..] ("l" when none); after the first nil no
/// more.
fn read_from(
    ev: *Eval,
    id: FileId,
    args: []const Value,
    from: usize,
    name: []const u8,
) Error![]const Value {
    if (cm_io.readable(ev.io.core.get(id))) |fl| return result_fail(ev, fl);
    const count = if (from < args.len) args.len - from else 1;
    var res: std.ArrayList(Value) = try .initCapacity(ev.arena, count);
    for (0..count) |k| {
        const r: cm_io.Read = if (from + k >= args.len) cm_io.read_one(
            ev.io.core.get(id),
            .line,
            0,
        ) else blk: {
            const fv = args[from + k];
            switch (fv.kind) {
                .int, .float => {
                    const n = try lib.check_int(ev, args, from + k, name);
                    break :blk cm_io.read_one(ev.io.core.get(id), .count, n);
                },
                .string => {
                    const format = cm_io.format_of(
                        value.as_str(&ev.o, fv),
                    ) orelse return lib.arg_error(ev, from + k, name, "invalid format");
                    break :blk cm_io.read_one(ev.io.core.get(id), format, 0);
                },
                else => return lib.arg_error(ev, from + k, name, "invalid format"),
            }
        };
        const v = switch (r) {
            .nil => NIL,
            .text => |s| try value.str_copy(&ev.o, ev.arena, s),
            .numeral => |s| value.str_to_number(s) orelse NIL,
        };
        res.appendAssumeCapacity(v);
        if (v.kind == .nil) break;
    }
    return res.items;
}

fn file_read(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const id = try file_arg(ev, args, 0, "read");
    return read_from(ev, id, args, 1, "read");
}

fn io_read(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const id = ev.io.core.input;
    if (ev.io.core.get(id).closed) return eval.throw_at_caller(ev, "default input file is closed");
    return read_from(ev, id, args, 0, "read");
}

/// io_lines_step: the iterator of f:lines and io.lines; vals: the file, then the formats. Named
/// "io.lines", it closes the file at the end.
fn lines_step(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    return lines_read(ev, f, false);
}

fn lines_step_close(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    return lines_read(ev, f, true);
}

fn lines_read(ev: *Eval, f: FuncId, closes: bool) Error![]const Value {
    const index = ev.o.native_index(@backingInt(f));
    const vals = ev.o.natives.items(.vals)[index];
    const id = ev.io.ids.get(vals[0].u.t).?;
    if (table_of(ev, id) != vals[0].u.t or ev.io.core.get(id).closed)
        return eval.throw_at_caller(ev, "file is already closed");
    const r = try read_from(ev, id, vals, 1, "lines");
    if ((r.len == 0 or r[0].kind == .nil) and closes) _ = try close_file(ev, id, false);
    return r;
}

/// io_lines_fn: the iterator over t with the formats.
fn lines_fn(ev: *Eval, t: TableId, formats: []const Value, closes: bool) Error!Value {
    const vals = try ev.arena.alloc(Value, formats.len + 1);
    vals[0] = value.table_value(t);
    @memcpy(vals[1..], formats);
    const native: value.Native = .{
        .builtin = if (closes) lines_step_close else lines_step,
        .name = if (closes) "io.lines" else "lines",
        .vals = vals,
    };
    return value.func_value(try ev.o.new_native(ev.arena, native));
}

fn file_lines(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    _ = try file_arg(ev, args, 0, "lines");
    return lib.ret1(ev, try lines_fn(ev, args[0].u.t, args[1..], false));
}

fn io_lines(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    if (lib.arg(args, 0).kind == .nil) {
        const id = ev.io.core.input;
        if (ev.io.core.get(id).closed) return eval.throw_at_caller(
            ev,
            "default input file is closed",
        );
        return lib.ret1(
            ev,
            try lines_fn(ev, table_of(ev, id), if (args.len > 1) args[1..] else &.{}, false),
        );
    }
    const path = try check_path(ev, args, 0, "lines");
    switch (try open_file(ev, path, "r")) {
        .fail => |fl| return eval.throw_at_caller(ev, fl.msg),
        .t => |t| return lib.ret1(ev, try lines_fn(ev, t, args[1..], true)),
    }
}

/// io_close_file: a failed store raises. ending: the end of the run closes it.
fn close_file(ev: *Eval, id: FileId, ending: bool) Error![]const Value {
    switch (try cm_io.close(&ev.io.core, ev.arena, id, ending)) {
        .err => |e| return if (ending) eval.throw(ev, e) else eval.throw_at_caller(ev, e),
        .standard => return lib.ret2(
            ev,
            NIL,
            try value.str_copy(&ev.o, ev.arena, cm_io.STD_CLOSE_LINE),
        ),
        .done => return lib.ret1(ev, value.TRUE),
        .pipe => |code| return lib.ret3(
            ev,
            if (code == 0) value.TRUE else NIL,
            try value.str_copy(&ev.o, ev.arena, "exit"),
            value.int_value(code),
        ),
    }
}

fn file_close(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const id = try file_arg(ev, args, 0, "close");
    return close_file(ev, id, false);
}

fn io_close(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    if (lib.arg(args, 0).kind == .nil) {
        const id = ev.io.core.output;
        if (ev.io.core.get(id).closed) return eval.throw_at_caller(ev, "attempt to use a closed " ++
            "file");
        return close_file(ev, id, false);
    }
    return file_close(ev, args, f);
}

fn file_flush(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const id = try file_arg(ev, args, 0, "flush");
    const err = try cm_io.flush(&ev.io.core, ev.arena, ev.io.core.get(id));
    if (err.len > 0) return eval.throw_at_caller(ev, err);
    return lib.ret1(ev, args[0]);
}

fn file_seek(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const id = try file_arg(ev, args, 0, "seek");
    var whence: []const u8 = "cur";
    if (lib.arg(args, 1).kind != .nil) whence = try check_path(ev, args, 1, "seek");
    const offset = try lib.opt_int(ev, args, 2, "seek", 0);
    const origin = cm_io.SEEK_ORIGINS.get(whence);
    switch (cm_io.seek(ev.io.core.get(id), origin, offset)) {
        .bad_whence => {
            const message = try ev.arena.print("invalid option '{s}'", .{whence});
            return lib.arg_error(ev, 1, "seek", message);
        },
        .fail => |fl| return result_fail(ev, fl),
        .pos => |p| return lib.ret1(ev, value.int_value(p)),
    }
}

fn file_setvbuf(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    _ = try file_arg(ev, args, 0, "setvbuf");
    return lib.ret1(ev, value.TRUE);
}

fn io_type(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    if (args.len == 0) return lib.arg_error(ev, 0, "type", "value expected");
    const v = args[0];
    if (v.kind == .table) {
        if (ev.io.ids.get(v.u.t)) |id| {
            const closed = table_of(ev, id) != v.u.t or ev.io.core.get(id).closed;
            const s = if (closed) "closed file" else "file";
            return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, s));
        }
    }
    return lib.ret1(ev, NIL);
}

const Slot = enum { input, output };

/// io_default: a name opens a file (r or w), a file becomes the default; the default is
/// returned.
fn default_file(ev: *Eval, args: []const Value, slot: Slot, name: []const u8) Error![]const Value {
    const v = lib.arg(args, 0);
    const at = switch (slot) {
        .input => &ev.io.core.input,
        .output => &ev.io.core.output,
    };
    switch (v.kind) {
        .nil => {},
        .string, .int, .float => {
            const path = try check_path(ev, args, 0, name);
            switch (try open_file(ev, path, if (slot == .input) "r" else "w")) {
                .fail => |fl| return eval.throw_at_caller(ev, fl.msg),
                .t => |t| at.* = ev.io.ids.get(t).?,
            }
        },
        else => at.* = try file_arg(ev, args, 0, name),
    }
    return lib.ret1(ev, value.table_value(table_of(ev, at.*)));
}

fn io_input(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    return default_file(ev, args, .input, "input");
}

fn io_output(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    return default_file(ev, args, .output, "output");
}

pub const POPEN_WRITE_LINE = "io.popen: mode \"w\" is not supported here: the command runs " ++
    "through the bash tool at once; write its input to a file and redirect it (cmd < file)";

fn io_popen(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    try eval.check_tainted_args(ev, args);
    const command = try check_path(ev, args, 0, "popen");
    const Mode = enum { r, w };
    const mode: Mode = if (lib.arg(args, 1).kind == .nil) .r else mode: {
        const spelling = try check_path(ev, args, 1, "popen");
        break :mode std.meta.stringToEnum(Mode, spelling) orelse
            return lib.arg_error(ev, 1, "popen", "invalid mode");
    };
    switch (mode) {
        .r => {},
        .w => return eval.throw_at_caller(ev, POPEN_WRITE_LINE),
    }
    switch (try cm_io.popen(&ev.io.core, ev.arena, command)) {
        .fail => |fl| return result_fail(ev, fl),
        .file => |id| return lib.ret1(ev, value.table_value(try new_table(ev, id))),
    }
}

fn io_tmpfile(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    _ = args;
    return switch (try cm_io.tmpfile(&ev.io.core, ev.arena)) {
        .fail => |fl| result_fail(ev, fl),
        .file => |id| lib.ret1(ev, value.table_value(try new_table(ev, id))),
    };
}

/// io_end: the end of a run without error: the open files stored (as Lua's state closes them at
/// exit), the unfinished stdout line out.
pub fn end(ev: *Eval) Error!void {
    const core = &ev.io.core;
    // each close removes the file from open
    while (core.open.items.len > 0) _ = try close_file(ev, core.open.items[0], true);
    if (core.line.items.len > 0) {
        defer core.line.clearRetainingCapacity();
        try host.out(ev, .text, core.line.items);
    }
}
