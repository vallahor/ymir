//! Native cross-platform filesystem builtins (`mv{}`, `cp{}`, `mkdir{}`, `rm{}`, `chmod{}`,
//! `ln{}`, `touch{}`) for codemode.
//! Accepts git-style argv tables (`mv{"a","b"}`, `cp{"-r","a","b"}`, `mkdir{"-p","a/b"}`,
//! `rm{"-rf","a"}`, `chmod{"+x","a.sh"}`, `ln{"-s","target","link"}`, `touch{"a","b"}`, or
//! `{args={...}, dir?, dry?, expect?, always?}`) and executes directly via Zig stdlib
//! (`std.Io.Dir`/`std.Io.File`) under Ymir's PolicyGate and sandbox capability checks across every
//! operand and recursive descendant.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const os_tag = @import("builtin").os.tag;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const lib = @import("../lua/lib.zig");
const platform_paths = @import("../platform/paths.zig");
const codemode = @import("codemode.zig");
const capability = @import("capability.zig");
const helpers = @import("helpers.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const LuaFailure = value.Error;

const ARGS_MAX: usize = 256;
const DEPTH_MAX: usize = 64;
const ENTRIES_MAX: usize = 50_000;

pub const Op = enum {
    mv,
    cp,
    mkdir,
    rm,
    chmod,
    ln,
    touch,

    pub fn name(op: Op) []const u8 {
        return @tagName(op);
    }

    pub fn usage(op: Op) []const u8 {
        return switch (op) {
            .mv => "mv{\"src\", \"dst\"} | mv{args={\"-f\"|\"-n\", \"src...\", \"dst\"}, dir?, dry?, expect?}",
            .cp => "cp{\"-r\", \"src\", \"dst\"} | cp{args={\"-r\"|\"-a\"|\"-n\", \"src...\", \"dst\"}, dir?, dry?, expect?}",
            .mkdir => "mkdir{\"-p\", \"a/b\"} | mkdir{args={\"-p\", \"dir...\"}, dir?, dry?, expect?}",
            .rm => "rm{\"-rf\", \"path\"} | rm{args={\"-r\"|\"-f\"|\"-d\", \"path...\"}, dir?, dry?, expect?}",
            .chmod => "chmod{\"+x\", \"script.sh\"} | " ++
                "chmod{args={\"-R\", \"0755\", \"path...\"}, dir?, dry?, expect?}",
            .ln => "ln{\"-s\", \"target\", \"link\"} | " ++
                "ln{args={\"-sf\", \"target\", \"link\"}, dir?, dry?, expect?}",
            .touch => "touch{\"a\", \"b\"} | " ++
                "touch{args={\"-c\", \"path...\"}, dir?, dry?, expect?}",
        };
    }

    pub fn valid_flags(op: Op) []const u8 {
        return switch (op) {
            .mv => "-f/--force, -n/--no-clobber, -v/--verbose, -T/--no-target-directory",
            .cp => "-r/-R/--recursive, -a/--archive, -f/--force, -n/--no-clobber, " ++
                "-P/--no-dereference, -p/--preserve, -v/--verbose, -T/--no-target-directory",
            .mkdir => "-p/--parents, -v/--verbose",
            .rm => "-r/-R/--recursive, -f/--force, -d/--dir, -v/--verbose",
            .chmod => "-R/--recursive, -v/--verbose",
            .ln => "-s/--symbolic, -f/--force, -n/--no-dereference, " ++
                "-T/--no-target-directory, -v/--verbose",
            .touch => "-c/--no-create, -v/--verbose",
        };
    }
};

pub const Expect = enum { ok, any, fail };

const Flags = struct {
    recursive: bool = false,
    force: bool = false,
    no_clobber: bool = false,
    parents: bool = false,
    empty_dir: bool = false,
    no_deref: bool = false,
    preserve: bool = false,
    verbose: bool = false,
    no_target_dir: bool = false,
    symbolic: bool = false,
    no_create: bool = false,
};

const ParsedCall = struct {
    flags: Flags = .{},
    operands: []const []const u8,
    dir: []const u8 = "",
    dry: bool = false,
    expect: Expect = .ok,
};

const PathPlan = struct {
    display: []const u8,
    resolved: []const u8,
};

const PairPlan = struct {
    src_display: []const u8,
    src_resolved: []const u8,
    dst_display: []const u8,
    dst_resolved: []const u8,
    src_kind: std.Io.File.Kind,
    skip_no_clobber: bool = false,
};

const WalkFrame = struct {
    path: []const u8,
    depth: usize,
};

const CopyFrame = struct {
    src: []const u8,
    dst: []const u8,
    depth: usize,
};

/// Executes `mv{}`, `cp{}`, `mkdir{}`, `rm{}`, `chmod{}`, `ln{}`, or `touch{}` from Lua under
/// Ymir's policy and sandbox.
pub fn run_lua(
    ev: *Eval,
    op: Op,
    args: []const Value,
    root: []const u8,
    home_env: []const u8,
    io_opt: ?std.Io,
) LuaFailure![]const Value {
    try eval.force_all_lazy(ev);
    try eval.check_tainted_args(ev, args);
    const parsed = try parse_call(ev, op, args);
    if (!parsed.dry) try codemode.refuse_mutating_after_read_error(ev);
    const io = io_opt orelse return finish_error(
        ev,
        op,
        parsed,
        try ev.arena.print("{s}: no file access in this run", .{op.name()}),
    );

    if (parsed.operands.len == 0) {
        return finish_error(
            ev,
            op,
            parsed,
            try ev.arena.print("{s}: missing path operand (usage: {s})", .{ op.name(), op.usage() }),
        );
    }

    const base_dir = try resolve_base_dir(ev, root, home_env, parsed.dir);
    return switch (op) {
        .mkdir => exec_mkdir(ev, io, base_dir, root, home_env, parsed),
        .rm => exec_rm(ev, io, base_dir, root, home_env, parsed),
        .mv => exec_mv(ev, io, base_dir, root, home_env, parsed),
        .cp => exec_cp(ev, io, base_dir, root, home_env, parsed),
        .chmod => exec_chmod(ev, io, base_dir, home_env, parsed),
        .ln => exec_ln(ev, io, base_dir, home_env, parsed),
        .touch => exec_touch(ev, io, base_dir, home_env, parsed),
    };
}

fn parse_call(ev: *Eval, op: Op, args: []const Value) LuaFailure!ParsedCall {
    if (args.len == 0) {
        return eval.throw(ev, try ev.arena.print("{s}: expects an argument table ({s})", .{
            op.name(),
            op.usage(),
        }));
    }
    var raw_argv: std.ArrayList([]const u8) = .empty;
    var dir: []const u8 = "";
    var dry = false;
    var expect: Expect = .ok;
    var flags: Flags = .{};
    var named_operands: std.ArrayList([]const u8) = .empty;
    var has_named_operands = false;
    var named_mode: ?[]const u8 = null;
    var named_dst: ?[]const u8 = null;
    var named_target: ?[]const u8 = null;
    var named_link: ?[]const u8 = null;

    if (args[0].kind == .string or args[0].kind == .int) {
        for (args) |arg| {
            const s = try coerce_argv_value(ev, op, arg, 0);
            if (raw_argv.items.len >= ARGS_MAX) {
                return eval.throw(ev, try ev.arena.print("{s}: too many arguments (max {d})", .{
                    op.name(),
                    ARGS_MAX,
                }));
            }
            try raw_argv.append(ev.arena, s);
        }
    } else if (args[0].kind == .table) {
        const tbl = args[0].u.t;
        const idx = @backingInt(tbl);
        const keys = ev.o.tables.items(.keys)[idx].items;
        const vals = ev.o.tables.items(.vals)[idx].items;

        var has_named_args = false;
        var has_positional = value.raw_get(&ev.o, tbl, value.int_value(1)).kind != .nil;

        const Field = enum {
            args,
            dir,
            dry,
            expect,
            always,
            path,
            paths,
            src,
            dst,
            mode,
            target,
            link,
            recursive,
            force,
            no_clobber,
            parents,
            archive,
            preserve,
            symbolic,
            no_deref,
            no_create,
            verbose,
        };

        for (keys, vals) |k, v| {
            if (v.kind == .nil) continue;
            if (k.kind == .int and k.u.i >= 1) {
                has_positional = true;
                continue;
            }
            if (k.kind != .string) {
                return eval.throw(ev, try ev.arena.print("{s}: invalid table key", .{op.name()}));
            }
            const field = value.as_str(&ev.o, k);
            const parsed_field = std.meta.stringToEnum(Field, field) orelse {
                return eval.throw(ev, try ev.arena.print(
                    "{s}: unknown field '{s}' (valid fields: {s}; or pass argv strings like {s})",
                    .{ op.name(), field, valid_fields_hint(op), op.usage() },
                ));
            };
            switch (parsed_field) {
                .args => {
                    has_named_args = true;
                    if (v.kind != .table) {
                        return eval.throw(
                            ev,
                            try ev.arena.print("{s}: args must be a string list", .{op.name()}),
                        );
                    }
                    try collect_array_strings(ev, op, v.u.t, &raw_argv);
                },
                .dir => {
                    if (v.kind != .string) {
                        return eval.throw(ev, try ev.arena.print("{s}: dir must be a string", .{
                            op.name(),
                        }));
                    }
                    dir = value.as_str(&ev.o, v);
                },
                .dry => {
                    if (v.kind != .bool) {
                        return eval.throw(ev, try ev.arena.print("{s}: dry must be a boolean", .{
                            op.name(),
                        }));
                    }
                    dry = v.u.b;
                },
                .expect => {
                    if (v.kind != .string) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: expect must be 'ok', 'any', or 'fail'",
                            .{op.name()},
                        ));
                    }
                    expect = std.meta.stringToEnum(Expect, value.as_str(&ev.o, v)) orelse {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown expect '{s}' (valid: ok, any, fail)",
                            .{ op.name(), value.as_str(&ev.o, v) },
                        ));
                    };
                },
                .always => {
                    if (v.kind != .bool) {
                        return eval.throw(ev, try ev.arena.print("{s}: always must be a boolean", .{
                            op.name(),
                        }));
                    }
                },
                .path, .paths => {
                    if (op != .mkdir and op != .rm and op != .chmod and op != .touch) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field '{s}' " ++
                                "(valid fields: {s}; or pass argv strings like {s})",
                            .{ op.name(), field, valid_fields_hint(op), op.usage() },
                        ));
                    }
                    has_named_operands = true;
                    try collect_str_or_list(ev, op, field, v, &named_operands);
                },
                .src => {
                    if (op != .mv and op != .cp) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field '{s}' " ++
                                "(valid fields: {s}; or pass argv strings like {s})",
                            .{ op.name(), field, valid_fields_hint(op), op.usage() },
                        ));
                    }
                    has_named_operands = true;
                    try collect_str_or_list(ev, op, field, v, &named_operands);
                },
                .dst => {
                    if (op != .mv and op != .cp) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field '{s}' " ++
                                "(valid fields: {s}; or pass argv strings like {s})",
                            .{ op.name(), field, valid_fields_hint(op), op.usage() },
                        ));
                    }
                    if (v.kind != .string) {
                        return eval.throw(
                            ev,
                            try ev.arena.print("{s}: dst must be a string", .{op.name()}),
                        );
                    }
                    has_named_operands = true;
                    named_dst = value.as_str(&ev.o, v);
                },
                .mode => {
                    if (op != .chmod) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field '{s}' " ++
                                "(valid fields: {s}; or pass argv strings like {s})",
                            .{ op.name(), field, valid_fields_hint(op), op.usage() },
                        ));
                    }
                    if (v.kind == .int) {
                        return eval.throw(
                            ev,
                            "chmod: mode must be an octal/symbolic string like \"0755\" " ++
                                "or \"+x\" (Lua parses bare 0755 as decimal 755)",
                        );
                    }
                    if (v.kind != .string) {
                        return eval.throw(
                            ev,
                            "chmod: mode must be a string like \"+x\" or \"0755\"",
                        );
                    }
                    has_named_operands = true;
                    named_mode = value.as_str(&ev.o, v);
                },
                .target => {
                    if (op != .ln) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field '{s}' " ++
                                "(valid fields: {s}; or pass argv strings like {s})",
                            .{ op.name(), field, valid_fields_hint(op), op.usage() },
                        ));
                    }
                    if (v.kind != .string) return eval.throw(ev, "ln: target must be a string");
                    has_named_operands = true;
                    named_target = value.as_str(&ev.o, v);
                },
                .link => {
                    if (op != .ln) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field '{s}' " ++
                                "(valid fields: {s}; or pass argv strings like {s})",
                            .{ op.name(), field, valid_fields_hint(op), op.usage() },
                        ));
                    }
                    if (v.kind != .string) return eval.throw(ev, "ln: link must be a string");
                    has_named_operands = true;
                    named_link = value.as_str(&ev.o, v);
                },
                .recursive => {
                    if (op != .cp and op != .rm and op != .chmod) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field 'recursive' (valid fields: {s})",
                            .{ op.name(), valid_fields_hint(op) },
                        ));
                    }
                    if (v.kind != .bool) return eval.throw(
                        ev,
                        try ev.arena.print("{s}: recursive must be a boolean", .{op.name()}),
                    );
                    flags.recursive = v.u.b;
                },
                .force => {
                    if (op != .mv and op != .cp and op != .rm and op != .ln) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field 'force' (valid fields: {s})",
                            .{ op.name(), valid_fields_hint(op) },
                        ));
                    }
                    if (v.kind != .bool) return eval.throw(
                        ev,
                        try ev.arena.print("{s}: force must be a boolean", .{op.name()}),
                    );
                    flags.force = v.u.b;
                    if (v.u.b) flags.no_clobber = false;
                },
                .no_clobber => {
                    if (op != .mv and op != .cp) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field 'no_clobber' (valid fields: {s})",
                            .{ op.name(), valid_fields_hint(op) },
                        ));
                    }
                    if (v.kind != .bool) return eval.throw(
                        ev,
                        try ev.arena.print("{s}: no_clobber must be a boolean", .{op.name()}),
                    );
                    flags.no_clobber = v.u.b;
                    if (v.u.b) flags.force = false;
                },
                .parents => {
                    if (op != .mkdir) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field 'parents' (valid fields: {s})",
                            .{ op.name(), valid_fields_hint(op) },
                        ));
                    }
                    if (v.kind != .bool) return eval.throw(ev, "mkdir: parents must be a boolean");
                    flags.parents = v.u.b;
                },
                .archive => {
                    if (op != .cp) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field 'archive' (valid fields: {s})",
                            .{ op.name(), valid_fields_hint(op) },
                        ));
                    }
                    if (v.kind != .bool) return eval.throw(ev, "cp: archive must be a boolean");
                    if (v.u.b) {
                        flags.recursive = true;
                        flags.no_deref = true;
                        flags.preserve = true;
                    }
                },
                .preserve => {
                    if (op != .cp) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field 'preserve' (valid fields: {s})",
                            .{ op.name(), valid_fields_hint(op) },
                        ));
                    }
                    if (v.kind != .bool) return eval.throw(ev, "cp: preserve must be a boolean");
                    flags.preserve = v.u.b;
                },
                .symbolic => {
                    if (op != .ln) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field 'symbolic' (valid fields: {s})",
                            .{ op.name(), valid_fields_hint(op) },
                        ));
                    }
                    if (v.kind != .bool) return eval.throw(ev, "ln: symbolic must be a boolean");
                    flags.symbolic = v.u.b;
                },
                .no_deref => {
                    if (op != .cp and op != .ln) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field 'no_deref' (valid fields: {s})",
                            .{ op.name(), valid_fields_hint(op) },
                        ));
                    }
                    if (v.kind != .bool) return eval.throw(
                        ev,
                        try ev.arena.print("{s}: no_deref must be a boolean", .{op.name()}),
                    );
                    flags.no_deref = v.u.b;
                },
                .no_create => {
                    if (op != .touch) {
                        return eval.throw(ev, try ev.arena.print(
                            "{s}: unknown field 'no_create' (valid fields: {s})",
                            .{ op.name(), valid_fields_hint(op) },
                        ));
                    }
                    if (v.kind != .bool) return eval.throw(
                        ev,
                        "touch: no_create must be a boolean",
                    );
                    flags.no_create = v.u.b;
                },
                .verbose => {
                    if (v.kind != .bool) return eval.throw(
                        ev,
                        try ev.arena.print("{s}: verbose must be a boolean", .{op.name()}),
                    );
                    flags.verbose = v.u.b;
                },
            }
        }
        if (has_named_args and has_positional) {
            return eval.throw(ev, try ev.arena.print(
                "{s}: do not mix positional argv strings with args={{...}}",
                .{op.name()},
            ));
        }
        if (has_named_operands and has_named_args) {
            return eval.throw(ev, try ev.arena.print(
                "{s}: do not mix named path/operand fields with args={{...}}",
                .{op.name()},
            ));
        }
        if (has_positional) {
            try collect_array_strings(ev, op, tbl, &raw_argv);
        }
    } else {
        return eval.throw(ev, try ev.arena.print("{s}: expects an argument table ({s})", .{
            op.name(),
            op.usage(),
        }));
    }

    var positional_operands: std.ArrayList([]const u8) = .empty;
    var stop_flags = false;
    for (raw_argv.items, 0..) |tok, arg_idx| {
        if (!stop_flags and std.mem.eql(u8, tok, "--")) {
            stop_flags = true;
            continue;
        }
        if (!stop_flags and tok.len >= 2 and tok[0] == '-') {
            if (op == .chmod and !has_named_operands and
                positional_operands.items.len == 0 and is_chmod_dash_mode(tok))
            {
                if (std.mem.eql(u8, tok, "-r") and arg_idx + 2 < raw_argv.items.len) {
                    if (parse_chmod_spec(ev.arena, raw_argv.items[arg_idx + 1])) |_| {
                        return eval.throw(
                            ev,
                            "chmod: '-r' removes read permission, not recursive; " ++
                                "use '-R' for recursive (or '--' before '-r' for mode -r)",
                        );
                    } else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidMode => {},
                    }
                }
                try positional_operands.append(ev.arena, tok);
                continue;
            }
            if (tok[1] == '-') {
                try apply_long_flag(ev, op, &flags, tok);
            } else {
                for (tok[1..]) |ch| {
                    try apply_short_flag(ev, op, &flags, ch);
                }
            }
            continue;
        }
        try positional_operands.append(ev.arena, tok);
    }

    var operands: std.ArrayList([]const u8) = .empty;
    if (has_named_operands) {
        if (positional_operands.items.len > 0) {
            return eval.throw(ev, try ev.arena.print(
                "{s}: do not mix named path/operand fields with positional path operands",
                .{op.name()},
            ));
        }
        switch (op) {
            .mv, .cp => {
                if (named_operands.items.len == 0 or named_dst == null) {
                    return eval.throw(ev, try ev.arena.print(
                        "{s}: named form requires both 'src' and 'dst'",
                        .{op.name()},
                    ));
                }
                for (named_operands.items) |s| try operands.append(ev.arena, s);
                try operands.append(ev.arena, named_dst.?);
            },
            .mkdir, .rm, .touch => {
                for (named_operands.items) |p| try operands.append(ev.arena, p);
            },
            .chmod => {
                if (named_mode == null or named_operands.items.len == 0) {
                    return eval.throw(
                        ev,
                        "chmod: named form requires both 'mode' and 'path'/'paths'",
                    );
                }
                try operands.append(ev.arena, named_mode.?);
                for (named_operands.items) |p| try operands.append(ev.arena, p);
            },
            .ln => {
                if (named_target == null or named_link == null) {
                    return eval.throw(ev, "ln: named form requires both 'target' and 'link'");
                }
                try operands.append(ev.arena, named_target.?);
                try operands.append(ev.arena, named_link.?);
            },
        }
    } else {
        operands = positional_operands;
    }

    return .{
        .flags = flags,
        .operands = operands.items,
        .dir = dir,
        .dry = dry,
        .expect = expect,
    };
}

fn valid_fields_hint(op: Op) []const u8 {
    return switch (op) {
        .mv => "args, dir, dry, expect, always, src, dst, force, no_clobber, verbose",
        .cp => "args, dir, dry, expect, always, src, dst, recursive, force, " ++
            "no_clobber, archive, preserve, no_deref, verbose",
        .mkdir => "args, dir, dry, expect, always, path, paths, parents, verbose",
        .rm => "args, dir, dry, expect, always, path, paths, recursive, force, verbose",
        .chmod => "args, dir, dry, expect, always, mode, path, paths, recursive, verbose",
        .ln => "args, dir, dry, expect, always, target, link, symbolic, force, no_deref, verbose",
        .touch => "args, dir, dry, expect, always, path, paths, no_create, verbose",
    };
}

fn collect_str_or_list(
    ev: *Eval,
    op: Op,
    field: []const u8,
    v: Value,
    out: *std.ArrayList([]const u8),
) LuaFailure!void {
    if (v.kind == .string) {
        if (out.items.len >= ARGS_MAX) {
            return eval.throw(ev, try ev.arena.print("{s}: too many arguments (max {d})", .{
                op.name(),
                ARGS_MAX,
            }));
        }
        try out.append(ev.arena, value.as_str(&ev.o, v));
        return;
    }
    if (v.kind == .table) {
        try collect_array_strings(ev, op, v.u.t, out);
        return;
    }
    return eval.throw(ev, try ev.arena.print("{s}: {s} must be a string or string list", .{
        op.name(),
        field,
    }));
}

fn collect_array_strings(
    ev: *Eval,
    op: Op,
    tbl: TableId,
    out: *std.ArrayList([]const u8),
) LuaFailure!void {
    var i: i64 = 1;
    while (i <= @as(i64, @intCast(ARGS_MAX)) + 1) : (i += 1) {
        const v = value.raw_get(&ev.o, tbl, value.int_value(i));
        if (v.kind == .nil) break;
        const s = try coerce_argv_value(ev, op, v, i);
        if (out.items.len >= ARGS_MAX) {
            return eval.throw(ev, try ev.arena.print("{s}: too many arguments (max {d})", .{
                op.name(),
                ARGS_MAX,
            }));
        }
        try out.append(ev.arena, s);
    }
}

fn coerce_argv_value(ev: *Eval, op: Op, v: Value, idx: i64) LuaFailure![]const u8 {
    if (v.kind == .string) return value.as_str(&ev.o, v);
    if (v.kind == .int) {
        if (op == .chmod) {
            return eval.throw(
                ev,
                "chmod: mode must be an octal/symbolic string like \"0755\" " ++
                    "or \"+x\" (Lua parses bare 0755 as decimal 755)",
            );
        }
        return try ev.arena.print("{d}", .{v.u.i});
    }
    if (idx > 0) {
        return eval.throw(ev, try ev.arena.print("{s}: argv item {d} must be a string", .{
            op.name(),
            idx,
        }));
    }
    return eval.throw(ev, try ev.arena.print("{s}: argv entries must be strings", .{op.name()}));
}

fn apply_short_flag(ev: *Eval, op: Op, flags: *Flags, ch: u8) LuaFailure!void {
    switch (op) {
        .mv => switch (ch) {
            'f' => {
                flags.force = true;
                flags.no_clobber = false;
            },
            'n' => {
                flags.no_clobber = true;
                flags.force = false;
            },
            'v' => flags.verbose = true,
            'T' => flags.no_target_dir = true,
            else => return bad_flag_char(ev, op, ch),
        },
        .cp => switch (ch) {
            'r', 'R' => flags.recursive = true,
            'a' => {
                flags.recursive = true;
                flags.no_deref = true;
                flags.preserve = true;
            },
            'f' => {
                flags.force = true;
                flags.no_clobber = false;
            },
            'n' => {
                flags.no_clobber = true;
                flags.force = false;
            },
            'P' => flags.no_deref = true,
            'p' => flags.preserve = true,
            'v' => flags.verbose = true,
            'T' => flags.no_target_dir = true,
            else => return bad_flag_char(ev, op, ch),
        },
        .mkdir => switch (ch) {
            'p' => flags.parents = true,
            'v' => flags.verbose = true,
            else => return bad_flag_char(ev, op, ch),
        },
        .rm => switch (ch) {
            'r', 'R' => flags.recursive = true,
            'f' => flags.force = true,
            'd' => flags.empty_dir = true,
            'v' => flags.verbose = true,
            else => return bad_flag_char(ev, op, ch),
        },
        .chmod => switch (ch) {
            'R' => flags.recursive = true,
            'v' => flags.verbose = true,
            else => return bad_flag_char(ev, op, ch),
        },
        .ln => switch (ch) {
            's' => flags.symbolic = true,
            'f' => flags.force = true,
            'n' => flags.no_deref = true,
            'T' => flags.no_target_dir = true,
            'v' => flags.verbose = true,
            else => return bad_flag_char(ev, op, ch),
        },
        .touch => switch (ch) {
            'c' => flags.no_create = true,
            'v' => flags.verbose = true,
            else => return bad_flag_char(ev, op, ch),
        },
    }
}

fn is_chmod_dash_mode(tok: []const u8) bool {
    if (tok.len < 2 or tok[0] != '-' or tok[1] == '-') return false;
    for (tok[1..]) |ch| {
        switch (ch) {
            'r', 'w', 'x', 'X', 's', 't', ',', '+', '-', '=', 'u', 'g', 'o', 'a' => {},
            else => return false,
        }
    }
    return true;
}

fn apply_long_flag(ev: *Eval, op: Op, flags: *Flags, flag: []const u8) LuaFailure!void {
    const LongFlag = enum {
        @"--recursive",
        @"--force",
        @"--no-clobber",
        @"--parents",
        @"--dir",
        @"--archive",
        @"--no-dereference",
        @"--preserve",
        @"--verbose",
        @"--no-target-directory",
        @"--symbolic",
        @"--no-create",
    };
    const parsed = std.meta.stringToEnum(LongFlag, flag) orelse return bad_flag_str(ev, op, flag);
    switch (parsed) {
        .@"--recursive" => if (op == .cp or op == .rm or op == .chmod) {
            flags.recursive = true;
        } else return bad_flag_str(ev, op, flag),
        .@"--force" => if (op == .mv or op == .cp or op == .rm or op == .ln) {
            flags.force = true;
            flags.no_clobber = false;
        } else return bad_flag_str(ev, op, flag),
        .@"--no-clobber" => if (op == .mv or op == .cp) {
            flags.no_clobber = true;
            flags.force = false;
        } else return bad_flag_str(ev, op, flag),
        .@"--parents" => if (op == .mkdir) {
            flags.parents = true;
        } else return bad_flag_str(ev, op, flag),
        .@"--dir" => if (op == .rm) {
            flags.empty_dir = true;
        } else return bad_flag_str(ev, op, flag),
        .@"--archive" => if (op == .cp) {
            flags.recursive = true;
            flags.no_deref = true;
            flags.preserve = true;
        } else return bad_flag_str(ev, op, flag),
        .@"--no-dereference" => if (op == .cp or op == .ln) {
            flags.no_deref = true;
        } else return bad_flag_str(ev, op, flag),
        .@"--preserve" => if (op == .cp) {
            flags.preserve = true;
        } else return bad_flag_str(ev, op, flag),
        .@"--verbose" => flags.verbose = true,
        .@"--no-target-directory" => if (op == .mv or op == .cp or op == .ln) {
            flags.no_target_dir = true;
        } else return bad_flag_str(ev, op, flag),
        .@"--symbolic" => if (op == .ln) {
            flags.symbolic = true;
        } else return bad_flag_str(ev, op, flag),
        .@"--no-create" => if (op == .touch) {
            flags.no_create = true;
        } else return bad_flag_str(ev, op, flag),
    }
}

fn bad_flag_char(ev: *Eval, op: Op, ch: u8) LuaFailure {
    return eval.throw(ev, try ev.arena.print(
        "{s}: unsupported flag '-{c}' (supported: {s})",
        .{ op.name(), ch, op.valid_flags() },
    ));
}

fn bad_flag_str(ev: *Eval, op: Op, flag: []const u8) LuaFailure {
    return eval.throw(ev, try ev.arena.print(
        "{s}: unsupported flag '{s}' (supported: {s})",
        .{ op.name(), flag, op.valid_flags() },
    ));
}

pub fn resolve_base_dir(
    ev: *Eval,
    root: []const u8,
    home_env: []const u8,
    dir: []const u8,
) LuaFailure![]const u8 {
    if (dir.len == 0) return root;
    try codemode.access_guard(ev, .read, dir);
    return platform_paths.tool_path(ev.arena, root, home_env, dir);
}

/// Runs both PolicyGate (`gate_check_path`) and sandbox (`access_guard`) on `path`.
pub fn guard_path(ev: *Eval, path: []const u8, cap_op: capability.Op) LuaFailure!void {
    const gate_tool: []const u8 = switch (cap_op) {
        .read => "read",
        .write => "fs_write",
        else => "fs_write",
    };
    const gate_args = try ev.arena.print("{{\"path\":{f}}}", .{std.json.fmt(path, .{})});
    const checked = try codemode.gate_check_path(ev, gate_tool, gate_args);
    if (checked.refused) |why| return eval.throw(ev, why);
    try codemode.access_guard(ev, cap_op, path);
}

/// Resolves `raw` against `base_dir` while preserving a trailing symlink leaf (unlike
/// `gate_check_path.resolved_path`, which dereferences links). Runs PolicyGate + sandbox checks.
pub fn resolve_and_guard(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    raw: []const u8,
    cap_op: capability.Op,
) LuaFailure![]const u8 {
    if (raw.len == 0) return eval.throw(ev, "path must not be empty");
    const lexical = try platform_paths.tool_path(ev.arena, base_dir, home_env, raw);
    try guard_path(ev, lexical, cap_op);
    return preserve_leaf_path(ev.arena, io, lexical);
}

/// Resolves only the parent directory canonically and re-attaches the final leaf component so a
/// symlink at the leaf is NEVER dereferenced.
fn preserve_leaf_path(arena: Allocator, io: std.Io, lexical: []const u8) Allocator.Error![]const u8 {
    const trimmed = std.mem.trimEnd(u8, lexical, "/\\");
    if (trimmed.len == 0) return lexical;
    const parent = std.fs.path.dirname(trimmed) orelse return lexical;
    const leaf = std.fs.path.basename(trimmed);
    if (leaf.len == 0 or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) {
        return lexical;
    }
    const real_parent = std.Io.Dir.cwd().realPathFileAlloc(io, parent, arena) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return trimmed,
        };
    return std.fs.path.join(arena, &.{ real_parent, leaf });
}

/// Canonicalizes `path` following symlinks (falling back to canonical parent + leaf if missing).
pub fn canonical_target(arena: Allocator, io: std.Io, path: []const u8) Allocator.Error![]const u8 {
    const resolved = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return preserve_leaf_path(arena, io, path),
    };
    return resolved;
}

/// Walks every descendant of `dir_path` (without following symlinks) and enforces BOTH PolicyGate
/// and sandbox `cap_op` on every entry before a directory delete or move.
pub fn guard_tree(
    ev: *Eval,
    io: std.Io,
    dir_path: []const u8,
    cap_op: capability.Op,
) LuaFailure!void {
    const cwd = std.Io.Dir.cwd();
    var stack: std.ArrayList(WalkFrame) = .empty;
    try stack.append(ev.arena, .{ .path = dir_path, .depth = 0 });
    var total_entries: usize = 0;

    while (stack.pop()) |frame| {
        if (frame.depth > DEPTH_MAX) {
            return eval.throw(ev, try ev.arena.print("directory depth limit ({d}) exceeded", .{
                DEPTH_MAX,
            }));
        }
        var dir = cwd.openDir(io, frame.path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return eval.throw(ev, try ev.arena.print("cannot inspect directory '{s}': {s}", .{
                frame.path,
                @errorName(err),
            })),
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch |err| {
            return eval.throw(ev, try ev.arena.print("cannot iterate directory '{s}': {s}", .{
                frame.path,
                @errorName(err),
            }));
        }) |entry| {
            total_entries += 1;
            if (total_entries > ENTRIES_MAX) {
                return eval.throw(ev, try ev.arena.print("entry limit ({d}) exceeded", .{
                    ENTRIES_MAX,
                }));
            }
            const child = try std.fs.path.join(ev.arena, &.{ frame.path, entry.name });
            try guard_path(ev, child, cap_op);
            if (entry.kind == .directory) {
                try stack.append(ev.arena, .{ .path = child, .depth = frame.depth + 1 });
            }
        }
    }
}

pub fn lstat_opt(io: std.Io, path: []const u8) !?std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        };
}

pub fn stat_follow_opt(io: std.Io, path: []const u8) !?std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = true }) catch |err|
        switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        };
}

fn is_windows_root_or_unc_share(path: []const u8) bool {
    const clean = std.mem.trimEnd(u8, path, "/\\");
    if (clean.len == 0) return true;
    // Drive roots: "C:", "C:\"
    if (clean.len == 2 and std.ascii.isAlphabetic(clean[0]) and clean[1] == ':') return true;
    // Extended-length Windows roots: "\\?\C:" or "\\.\C:"
    if (clean.len >= 4 and clean[0] == '\\' and clean[1] == '\\' and
        (clean[2] == '?' or clean[2] == '.') and clean[3] == '\\')
    {
        const rest = clean[4..];
        if (rest.len == 0) return true;
        if (rest.len == 2 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':') return true;
    }
    // UNC server or share roots: "\\server" or "\\server\share"
    if (clean.len >= 2 and ((clean[0] == '\\' and clean[1] == '\\') or
        (clean[0] == '/' and clean[1] == '/')))
    {
        const rest = std.mem.trimStart(u8, clean[2..], "/\\");
        var comps: usize = 0;
        var it = std.mem.tokenizeAny(u8, rest, "/\\");
        while (it.next()) |_| comps += 1;
        if (comps <= 2) return true;
    }
    return false;
}

fn is_dangerous_rm_target(
    arena: Allocator,
    io: std.Io,
    target: []const u8,
    root: []const u8,
    home_env: []const u8,
) Allocator.Error!bool {
    if (is_windows_root_or_unc_share(target)) return true;
    const clean = std.mem.trimEnd(u8, target, "/\\");
    const base = std.fs.path.basename(clean);
    if (std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return true;

    const target_is_link = if (lstat_opt(io, target) catch null) |st|
        st.kind == .sym_link
    else
        false;
    const real_target = if (target_is_link)
        try preserve_leaf_path(arena, io, target)
    else
        try canonical_target(arena, io, target);
    if (is_windows_root_or_unc_share(real_target)) return true;
    const real_clean = std.mem.trimEnd(u8, real_target, "/\\");

    if (root.len > 0) {
        const real_root = try canonical_target(arena, io, root);
        const root_clean = std.mem.trimEnd(u8, real_root, "/\\");
        if (platform_paths.equal(.native, real_clean, root_clean)) return true;
        if (is_ancestor_path(real_clean, root_clean)) return true;
    }

    if (home_env.len > 0) {
        const real_home = try canonical_target(arena, io, home_env);
        const home_clean = std.mem.trimEnd(u8, real_home, "/\\");
        if (platform_paths.equal(.native, real_clean, home_clean)) return true;
        if (is_ancestor_path(real_clean, home_clean)) return true;
    }
    return false;
}

/// Returns true when `ancestor` is a parent directory of `descendant` (or equal).
pub fn is_ancestor_path(ancestor: []const u8, descendant: []const u8) bool {
    const a = std.mem.trimEnd(u8, ancestor, "/\\");
    const d = std.mem.trimEnd(u8, descendant, "/\\");
    if (a.len == 0 or d.len < a.len) return false;
    if (d.len == a.len) return platform_paths.equal(.native, a, d);
    if (!platform_paths.equal(.native, a, d[0..a.len])) return false;
    return d[a.len] == '/' or d[a.len] == '\\';
}

fn has_trailing_sep(p: []const u8) bool {
    return p.len > 0 and (p[p.len - 1] == '/' or p[p.len - 1] == '\\');
}

fn exec_mkdir(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    _: []const u8,
    home_env: []const u8,
    parsed: ParsedCall,
) LuaFailure![]const Value {
    var plans: std.ArrayList(PathPlan) = .empty;
    for (parsed.operands) |raw| {
        const resolved = try resolve_and_guard(ev, io, base_dir, home_env, raw, .write);
        const existing_follow = stat_follow_opt(io, resolved) catch |err| {
            return finish_error(ev, .mkdir, parsed, try ev.arena.print("mkdir({s}): {s}", .{
                raw,
                @errorName(err),
            }));
        };
        const existing_lstat = lstat_opt(io, resolved) catch |err| {
            return finish_error(ev, .mkdir, parsed, try ev.arena.print("mkdir({s}): {s}", .{
                raw,
                @errorName(err),
            }));
        };
        if (existing_follow) |st| {
            if (parsed.flags.parents and st.kind == .directory) {
                // With -p, an existing dir (or symlink to dir) is a clean no-op (count=0).
                continue;
            }
            return finish_error(ev, .mkdir, parsed, try ev.arena.print(
                "mkdir: cannot create directory '{s}': path already exists",
                .{raw},
            ));
        } else if (existing_lstat != null) {
            return finish_error(ev, .mkdir, parsed, try ev.arena.print(
                "mkdir: cannot create directory '{s}': path already exists",
                .{raw},
            ));
        } else if (!parsed.flags.parents) {
            if (std.fs.path.dirname(resolved)) |parent| {
                const pst = stat_follow_opt(io, parent) catch |err| {
                    return finish_error(ev, .mkdir, parsed, try ev.arena.print("mkdir({s}): {s}", .{
                        raw,
                        @errorName(err),
                    }));
                };
                if (pst == null) {
                    var planned_parent = false;
                    for (plans.items) |prev| {
                        if (platform_paths.equal(.native, prev.resolved, parent)) {
                            planned_parent = true;
                            break;
                        }
                    }
                    if (!planned_parent) {
                        return finish_error(ev, .mkdir, parsed, try ev.arena.print(
                            "mkdir: cannot create '{s}': parent directory does not exist (use -p)",
                            .{raw},
                        ));
                    }
                } else if (pst.?.kind != .directory) {
                    return finish_error(ev, .mkdir, parsed, try ev.arena.print(
                        "mkdir: cannot create '{s}': parent path is not a directory",
                        .{raw},
                    ));
                }
            }
        } else {
            // With -p, ensure no existing ancestor component is a regular file.
            var cur = std.fs.path.dirname(resolved);
            var steps: usize = 0;
            while (cur) |anc| : (steps += 1) {
                if (steps > DEPTH_MAX) break;
                const ast = stat_follow_opt(io, anc) catch null;
                if (ast) |st| {
                    if (st.kind != .directory) {
                        return finish_error(ev, .mkdir, parsed, try ev.arena.print(
                            "mkdir: cannot create '{s}': ancestor '{s}' is not a directory",
                            .{ raw, anc },
                        ));
                    }
                    break;
                }
                const next_anc = std.fs.path.dirname(anc);
                if (next_anc == null or std.mem.eql(u8, next_anc.?, anc)) break;
                cur = next_anc;
            }
        }
        try plans.append(ev.arena, .{ .display = raw, .resolved = resolved });
    }

    var created: std.ArrayList([]const u8) = .empty;
    if (!parsed.dry and plans.items.len > 0) {
        const call_idx = try codemode.before_git_effect(ev, "mkdir");
        var failed = true;
        defer codemode.finish_git_effect(ev, call_idx, failed);
        for (plans.items) |p| {
            if (parsed.flags.parents) {
                std.Io.Dir.cwd().createDirPath(io, p.resolved) catch |err| {
                    if (parsed.expect != .ok) failed = false;
                    return finish_error(ev, .mkdir, parsed, try ev.arena.print("mkdir({s}): {s}", .{
                        p.display,
                        @errorName(err),
                    }));
                };
            } else {
                std.Io.Dir.cwd().createDir(io, p.resolved, .default_dir) catch |err| {
                    if (parsed.expect != .ok) failed = false;
                    return finish_error(ev, .mkdir, parsed, try ev.arena.print("mkdir({s}): {s}", .{
                        p.display,
                        @errorName(err),
                    }));
                };
            }
            try created.append(ev.arena, p.display);
        }
        failed = false;
    } else {
        for (plans.items) |p| try created.append(ev.arena, p.display);
    }

    const summary = try format_summary(ev.arena, .mkdir, created.items, parsed.dry, parsed.flags.verbose);
    return finish_ok(ev, .mkdir, parsed, created.items, summary);
}

fn exec_rm(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    root: []const u8,
    home_env: []const u8,
    parsed: ParsedCall,
) LuaFailure![]const Value {
    const RmItem = struct {
        display: []const u8,
        resolved: []const u8,
        kind: std.Io.File.Kind,
    };
    var items: std.ArrayList(RmItem) = .empty;
    for (parsed.operands) |raw| {
        const resolved = try resolve_and_guard(ev, io, base_dir, home_env, raw, .write);
        if (try is_dangerous_rm_target(ev.arena, io, resolved, root, home_env)) {
            return eval.throw(ev, try ev.arena.print(
                "rm: refused to remove protected root/home/workspace path '{s}'",
                .{raw},
            ));
        }
        const st_opt = lstat_opt(io, resolved) catch |err| {
            return finish_error(ev, .rm, parsed, try ev.arena.print("rm({s}): {s}", .{
                raw,
                @errorName(err),
            }));
        };
        const st = st_opt orelse {
            if (parsed.flags.force) continue;
            return finish_error(ev, .rm, parsed, try ev.arena.print(
                "rm: cannot remove '{s}': no such file or directory",
                .{raw},
            ));
        };
        if (st.kind == .directory and !parsed.flags.recursive and !parsed.flags.empty_dir) {
            return finish_error(ev, .rm, parsed, try ev.arena.print(
                "rm: cannot remove '{s}': is a directory (use -r or -d)",
                .{raw},
            ));
        }
        if (st.kind == .directory and parsed.flags.recursive) {
            try guard_tree(ev, io, resolved, .write);
        }
        try items.append(ev.arena, .{ .display = raw, .resolved = resolved, .kind = st.kind });
    }

    var removed: std.ArrayList([]const u8) = .empty;
    if (!parsed.dry and items.items.len > 0) {
        const call_idx = try codemode.before_git_effect(ev, "rm");
        var failed = true;
        defer codemode.finish_git_effect(ev, call_idx, failed);
        for (items.items) |it| {
            switch (it.kind) {
                .directory => {
                    if (parsed.flags.recursive) {
                        std.Io.Dir.cwd().deleteTree(io, it.resolved) catch |err| {
                            if (parsed.expect != .ok) failed = false;
                            return finish_error(ev, .rm, parsed, try ev.arena.print(
                                "rm({s}): {s}",
                                .{ it.display, @errorName(err) },
                            ));
                        };
                    } else {
                        std.Io.Dir.cwd().deleteDir(io, it.resolved) catch |err| {
                            if (parsed.expect != .ok) failed = false;
                            const hint = if (err == error.DirNotEmpty)
                                " (directory not empty; use -r)"
                            else
                                "";
                            return finish_error(ev, .rm, parsed, try ev.arena.print(
                                "rm({s}): {s}{s}",
                                .{ it.display, @errorName(err), hint },
                            ));
                        };
                    }
                },
                .sym_link => {
                    // Never follow symlinks: unlink the link itself (Windows dir links use deleteDir).
                    std.Io.Dir.cwd().deleteFile(io, it.resolved) catch |err| {
                        if (os_tag == .windows and
                            (err == error.IsDir or err == error.AccessDenied))
                        {
                            std.Io.Dir.cwd().deleteDir(io, it.resolved) catch |dir_err| {
                                if (parsed.expect != .ok) failed = false;
                                return finish_error(ev, .rm, parsed, try ev.arena.print(
                                    "rm({s}): {s}",
                                    .{ it.display, @errorName(dir_err) },
                                ));
                            };
                        } else {
                            if (parsed.expect != .ok) failed = false;
                            return finish_error(ev, .rm, parsed, try ev.arena.print(
                                "rm({s}): {s}",
                                .{ it.display, @errorName(err) },
                            ));
                        }
                    };
                },
                else => {
                    std.Io.Dir.cwd().deleteFile(io, it.resolved) catch |err| {
                        if (parsed.expect != .ok) failed = false;
                        return finish_error(ev, .rm, parsed, try ev.arena.print("rm({s}): {s}", .{
                            it.display,
                            @errorName(err),
                        }));
                    };
                },
            }
            try codemode.note_path_changed(ev, it.resolved);
            try removed.append(ev.arena, it.display);
        }
        failed = false;
    } else {
        for (items.items) |it| try removed.append(ev.arena, it.display);
    }

    const summary = try format_summary(ev.arena, .rm, removed.items, parsed.dry, parsed.flags.verbose);
    return finish_ok(ev, .rm, parsed, removed.items, summary);
}

fn plan_pairs(
    ev: *Eval,
    io: std.Io,
    op: Op,
    base_dir: []const u8,
    home_env: []const u8,
    parsed: ParsedCall,
    src_cap: capability.Op,
) LuaFailure!union(enum) { pairs: []const PairPlan, err_msg: []const u8 } {
    assert(op == .mv or op == .cp);
    if (parsed.operands.len < 2) {
        return .{ .err_msg = try ev.arena.print(
            "{s}: requires source and destination paths ({s})",
            .{ op.name(), op.usage() },
        ) };
    }
    const sources = parsed.operands[0 .. parsed.operands.len - 1];
    const dst_raw = parsed.operands[parsed.operands.len - 1];
    const dst_base_resolved = try resolve_and_guard(ev, io, base_dir, home_env, dst_raw, .write);
    // Follow symlinks on dst when checking if it is an existing directory (unless -T).
    const dst_stat = (if (parsed.flags.no_target_dir)
        lstat_opt(io, dst_base_resolved)
    else
        stat_follow_opt(io, dst_base_resolved)) catch |err| {
        return .{ .err_msg = try ev.arena.print("{s}({s}): {s}", .{
            op.name(),
            dst_raw,
            @errorName(err),
        }) };
    };
    const dst_is_dir = dst_stat != null and dst_stat.?.kind == .directory;
    if (sources.len > 1 and !dst_is_dir) {
        return .{ .err_msg = try ev.arena.print(
            "{s}: target '{s}' is not a directory (required for multiple sources)",
            .{ op.name(), dst_raw },
        ) };
    }
    if (has_trailing_sep(dst_raw) and !dst_is_dir) {
        return .{ .err_msg = try ev.arena.print(
            "{s}: target '{s}' is not a directory",
            .{ op.name(), dst_raw },
        ) };
    }

    var pairs: std.ArrayList(PairPlan) = .empty;
    for (sources) |src_raw| {
        const src_resolved = try resolve_and_guard(ev, io, base_dir, home_env, src_raw, src_cap);
        if (src_cap == .write) {
            try guard_path(ev, src_resolved, .read);
        }
        const src_lstat = (lstat_opt(io, src_resolved) catch |err| {
            return .{ .err_msg = try ev.arena.print("{s}({s}): {s}", .{
                op.name(),
                src_raw,
                @errorName(err),
            }) };
        }) orelse {
            return .{ .err_msg = try ev.arena.print(
                "{s}: cannot stat '{s}': no such file or directory",
                .{ op.name(), src_raw },
            ) };
        };

        var effective_kind = src_lstat.kind;
        if (op == .cp and src_lstat.kind == .sym_link and !parsed.flags.no_deref) {
            // Top-level cp without -P/-a follows the symlink target (guarded).
            const canon_src = try canonical_target(ev.arena, io, src_resolved);
            try guard_path(ev, canon_src, .read);
            if (stat_follow_opt(io, src_resolved) catch null) |fst| {
                effective_kind = fst.kind;
            }
        }
        if (op == .cp and effective_kind == .directory and !parsed.flags.recursive) {
            return .{ .err_msg = try ev.arena.print(
                "cp: '{s}' is a directory (use -r)",
                .{src_raw},
            ) };
        }
        if (op == .mv and effective_kind == .directory) {
            try guard_tree(ev, io, src_resolved, .write);
        }

        const into_dir = dst_is_dir and (!parsed.flags.no_target_dir or sources.len > 1);
        const src_base = std.fs.path.basename(std.mem.trimEnd(u8, src_resolved, "/\\"));
        if (into_dir and (src_base.len == 0 or
            std.mem.eql(u8, src_base, ".") or
            std.mem.eql(u8, src_base, "..")))
        {
            return .{ .err_msg = try ev.arena.print(
                "{s}: cannot derive target filename from '{s}'",
                .{ op.name(), src_raw },
            ) };
        }
        const target_display = if (into_dir)
            try std.fs.path.join(ev.arena, &.{ dst_raw, src_base })
        else
            dst_raw;
        const target_resolved = if (into_dir) blk: {
            const dst_dir_canon = try canonical_target(ev.arena, io, dst_base_resolved);
            const joined = try std.fs.path.join(ev.arena, &.{ dst_dir_canon, src_base });
            try guard_path(ev, joined, .write);
            break :blk joined;
        } else dst_base_resolved;

        const src_canon = try canonical_target(ev.arena, io, src_resolved);
        const dst_canon = try canonical_target(ev.arena, io, target_resolved);
        const case_only_mv = op == .mv and
            !std.mem.eql(
                u8,
                std.fs.path.basename(std.mem.trimEnd(u8, src_resolved, "/\\")),
                std.fs.path.basename(std.mem.trimEnd(u8, target_resolved, "/\\")),
            );
        if (platform_paths.equal(.native, src_canon, dst_canon) and !case_only_mv) {
            return .{ .err_msg = try ev.arena.print(
                "{s}: '{s}' and '{s}' are the same path",
                .{ op.name(), src_raw, target_display },
            ) };
        }
        if (effective_kind == .directory and is_ancestor_path(src_canon, dst_canon)) {
            return .{ .err_msg = try ev.arena.print(
                "{s}: cannot {s} directory '{s}' into a subdirectory of itself '{s}'",
                .{ op.name(), if (op == .mv) "move" else "copy", src_raw, target_display },
            ) };
        }

        const target_stat = lstat_opt(io, target_resolved) catch |err| {
            return .{ .err_msg = try ev.arena.print("{s}({s}): {s}", .{
                op.name(),
                target_display,
                @errorName(err),
            }) };
        };
        const skip = target_stat != null and parsed.flags.no_clobber;
        try pairs.append(ev.arena, .{
            .src_display = src_raw,
            .src_resolved = src_resolved,
            .dst_display = target_display,
            .dst_resolved = target_resolved,
            .src_kind = effective_kind,
            .skip_no_clobber = skip,
        });
    }
    return .{ .pairs = pairs.items };
}

fn exec_mv(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    root: []const u8,
    home_env: []const u8,
    parsed: ParsedCall,
) LuaFailure![]const Value {
    const plan_res = try plan_pairs(ev, io, .mv, base_dir, home_env, parsed, .write);
    const pairs = switch (plan_res) {
        .pairs => |p| p,
        .err_msg => |msg| return finish_error(ev, .mv, parsed, msg),
    };
    for (pairs) |pair| {
        if (try is_dangerous_rm_target(ev.arena, io, pair.src_resolved, root, home_env)) {
            return eval.throw(ev, try ev.arena.print(
                "mv: refused to move protected root/home/workspace path '{s}'",
                .{pair.src_display},
            ));
        }
    }

    var moved: std.ArrayList([]const u8) = .empty;
    if (!parsed.dry) {
        const call_idx = try codemode.before_git_effect(ev, "mv");
        var failed = true;
        defer codemode.finish_git_effect(ev, call_idx, failed);
        const cwd = std.Io.Dir.cwd();
        for (pairs) |pair| {
            if (pair.skip_no_clobber) continue;
            if (parsed.flags.no_clobber and (lstat_opt(io, pair.dst_resolved) catch null) != null) {
                continue;
            }
            cwd.rename(pair.src_resolved, cwd, pair.dst_resolved, io) catch |err| switch (err) {
                error.CrossDevice => {
                    copy_entry(
                        ev,
                        io,
                        pair.src_resolved,
                        pair.dst_resolved,
                        pair.src_kind,
                        true,
                    ) catch |cp_err| switch (cp_err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.LuaError => return error.LuaError,
                        else => {
                            if (parsed.expect != .ok) failed = false;
                            return finish_error(ev, .mv, parsed, try ev.arena.print(
                                "mv({s} -> {s}): cross-device copy failed: {s}",
                                .{ pair.src_display, pair.dst_display, @errorName(cp_err) },
                            ));
                        },
                    };
                    if (pair.src_kind == .directory) {
                        cwd.deleteTree(io, pair.src_resolved) catch |del_err| {
                            if (parsed.expect != .ok) failed = false;
                            return finish_error(ev, .mv, parsed, try ev.arena.print(
                                "mv({s} -> {s}): cross-device cleanup failed: {s}",
                                .{ pair.src_display, pair.dst_display, @errorName(del_err) },
                            ));
                        };
                    } else {
                        cwd.deleteFile(io, pair.src_resolved) catch |del_err| {
                            if (parsed.expect != .ok) failed = false;
                            return finish_error(ev, .mv, parsed, try ev.arena.print(
                                "mv({s} -> {s}): cross-device cleanup failed: {s}",
                                .{ pair.src_display, pair.dst_display, @errorName(del_err) },
                            ));
                        };
                    }
                },
                else => {
                    if (parsed.expect != .ok) failed = false;
                    const hint = if (err == error.FileNotFound)
                        " (parent directory does not exist; use mkdir -p)"
                    else
                        "";
                    return finish_error(ev, .mv, parsed, try ev.arena.print(
                        "mv({s} -> {s}): {s}{s}",
                        .{ pair.src_display, pair.dst_display, @errorName(err), hint },
                    ));
                },
            };
            try codemode.note_path_changed(ev, pair.src_resolved);
            try codemode.note_path_changed(ev, pair.dst_resolved);
            try moved.append(ev.arena, pair.dst_display);
        }
        failed = false;
    } else {
        for (pairs) |pair| {
            if (!pair.skip_no_clobber) try moved.append(ev.arena, pair.dst_display);
        }
    }

    const summary = if (pairs.len == 1 and moved.items.len == 1)
        try ev.arena.print("{s}mv: {s} -> {s}", .{
            if (parsed.dry) "[dry] " else "",
            pairs[0].src_display,
            pairs[0].dst_display,
        })
    else
        try format_summary(ev.arena, .mv, moved.items, parsed.dry, parsed.flags.verbose);
    return finish_ok(ev, .mv, parsed, moved.items, summary);
}

fn exec_cp(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    _: []const u8,
    home_env: []const u8,
    parsed: ParsedCall,
) LuaFailure![]const Value {
    const plan_res = try plan_pairs(ev, io, .cp, base_dir, home_env, parsed, .read);
    const pairs = switch (plan_res) {
        .pairs => |p| p,
        .err_msg => |msg| return finish_error(ev, .cp, parsed, msg),
    };

    var copied: std.ArrayList([]const u8) = .empty;
    if (!parsed.dry) {
        const call_idx = try codemode.before_git_effect(ev, "cp");
        var failed = true;
        defer codemode.finish_git_effect(ev, call_idx, failed);
        for (pairs) |pair| {
            if (pair.skip_no_clobber) continue;
            if (parsed.flags.no_clobber and (lstat_opt(io, pair.dst_resolved) catch null) != null) {
                continue;
            }
            copy_entry(
                ev,
                io,
                pair.src_resolved,
                pair.dst_resolved,
                pair.src_kind,
                parsed.flags.no_deref,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.LuaError => return error.LuaError,
                else => {
                    if (parsed.expect != .ok) failed = false;
                    const hint = if (err == error.FileNotFound)
                        " (parent directory does not exist; use mkdir -p)"
                    else
                        "";
                    return finish_error(ev, .cp, parsed, try ev.arena.print(
                        "cp({s} -> {s}): {s}{s}",
                        .{ pair.src_display, pair.dst_display, @errorName(err), hint },
                    ));
                },
            };
            try codemode.note_path_changed(ev, pair.dst_resolved);
            try copied.append(ev.arena, pair.dst_display);
        }
        failed = false;
    } else {
        for (pairs) |pair| {
            if (!pair.skip_no_clobber) try copied.append(ev.arena, pair.dst_display);
        }
    }

    const summary = if (pairs.len == 1 and copied.items.len == 1)
        try ev.arena.print("{s}cp: {s} -> {s}", .{
            if (parsed.dry) "[dry] " else "",
            pairs[0].src_display,
            pairs[0].dst_display,
        })
    else
        try format_summary(ev.arena, .cp, copied.items, parsed.dry, parsed.flags.verbose);
    return finish_ok(ev, .cp, parsed, copied.items, summary);
}

fn unlink_if_symlink(io: std.Io, path: []const u8) !void {
    if (try lstat_opt(io, path)) |st| {
        if (st.kind == .sym_link) {
            try std.Io.Dir.cwd().deleteFile(io, path);
        }
    }
}

fn copy_entry(
    ev: *Eval,
    io: std.Io,
    src_root: []const u8,
    dst_root: []const u8,
    kind: std.Io.File.Kind,
    no_deref: bool,
) !void {
    const cwd = std.Io.Dir.cwd();
    if (kind == .sym_link) {
        if (no_deref) {
            try copy_symlink(io, src_root, dst_root);
            return;
        }
        try guard_path(ev, src_root, .read);
        try unlink_if_symlink(io, dst_root);
        try cwd.copyFile(src_root, cwd, dst_root, io, .{});
        return;
    }
    if (kind != .directory) {
        try unlink_if_symlink(io, dst_root);
        try cwd.copyFile(src_root, cwd, dst_root, io, .{});
        return;
    }

    // Iterative bounded directory tree copy: guards EVERY descendant through both PolicyGate and
    // sandbox, unlinks pre-existing dst symlinks before writing, and preserves nested symlinks.
    var stack: std.ArrayList(CopyFrame) = .empty;
    try stack.append(ev.arena, .{ .src = src_root, .dst = dst_root, .depth = 0 });
    var total_entries: usize = 0;

    while (stack.pop()) |frame| {
        if (frame.depth > DEPTH_MAX) {
            return eval.throw(ev, try ev.arena.print("cp: directory depth limit ({d}) exceeded", .{
                DEPTH_MAX,
            }));
        }
        try guard_path(ev, frame.src, .read);
        try guard_path(ev, frame.dst, .write);
        try cwd.createDirPath(io, frame.dst);

        var dir = try cwd.openDir(io, frame.src, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            total_entries += 1;
            if (total_entries > ENTRIES_MAX) {
                return eval.throw(ev, try ev.arena.print("cp: entry limit ({d}) exceeded", .{
                    ENTRIES_MAX,
                }));
            }
            const child_src = try std.fs.path.join(ev.arena, &.{ frame.src, entry.name });
            const child_dst = try std.fs.path.join(ev.arena, &.{ frame.dst, entry.name });
            try guard_path(ev, child_src, .read);
            try guard_path(ev, child_dst, .write);
            switch (entry.kind) {
                .directory => try stack.append(ev.arena, .{
                    .src = child_src,
                    .dst = child_dst,
                    .depth = frame.depth + 1,
                }),
                .sym_link => try copy_symlink(io, child_src, child_dst),
                .file => {
                    try unlink_if_symlink(io, child_dst);
                    try cwd.copyFile(child_src, cwd, child_dst, io, .{});
                },
                else => {},
            }
        }
    }
}

fn copy_symlink(io: std.Io, src: []const u8, dst: []const u8) !void {
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().readLink(io, src, &link_buf);
    const target = link_buf[0..n];
    const target_is_dir = if (stat_follow_opt(io, src) catch null) |st|
        st.kind == .directory
    else
        false;
    std.Io.Dir.cwd().deleteFile(io, dst) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try std.Io.Dir.cwd().symLink(io, target, dst, .{ .is_directory = target_is_dir });
}

const ChmodOp = enum { add, remove, set };

const ChmodClause = struct {
    who_mask: u16,
    op: ChmodOp,
    perm_bits: u16,
    conditional_x: bool,
    special_bits: u16,
};

const ChmodSpec = union(enum) {
    octal: u16,
    symbolic: []const ChmodClause,
};

fn parse_chmod_spec(
    arena: Allocator,
    spec: []const u8,
) error{ OutOfMemory, InvalidMode }!ChmodSpec {
    if (spec.len == 0) return error.InvalidMode;

    // Octal mode: optional leading `0o`, then 1..4 octal digits (e.g. `755`, `0755`, `0644`).
    const oct_slice = if (std.mem.startsWith(u8, spec, "0o") or std.mem.startsWith(u8, spec, "0O"))
        spec[2..]
    else
        spec;
    if (oct_slice.len >= 1 and oct_slice.len <= 4) {
        var all_octal = true;
        for (oct_slice) |ch| {
            if (ch < '0' or ch > '7') {
                all_octal = false;
                break;
            }
        }
        if (all_octal) {
            const val = std.fmt.parseInt(u16, oct_slice, 8) catch return error.InvalidMode;
            return .{ .octal = val };
        }
    }

    var clauses: std.ArrayList(ChmodClause) = .empty;
    var parts = std.mem.splitScalar(u8, spec, ',');
    while (parts.next()) |part| {
        if (part.len == 0) return error.InvalidMode;
        var idx: usize = 0;
        var who: u16 = 0;
        while (idx < part.len) : (idx += 1) {
            switch (part[idx]) {
                'u' => who |= 0o700,
                'g' => who |= 0o070,
                'o' => who |= 0o007,
                'a' => who |= 0o777,
                else => break,
            }
        }
        if (who == 0) who = 0o777;
        if (idx >= part.len) return error.InvalidMode;

        var parsed_action = false;
        while (idx < part.len) {
            const action: ChmodOp = switch (part[idx]) {
                '+' => .add,
                '-' => .remove,
                '=' => .set,
                else => return error.InvalidMode,
            };
            idx += 1;
            parsed_action = true;
            var perm_bits: u16 = 0;
            var conditional_x = false;
            var special_bits: u16 = 0;
            while (idx < part.len) : (idx += 1) {
                switch (part[idx]) {
                    'r' => perm_bits |= 0o444,
                    'w' => perm_bits |= 0o222,
                    'x' => perm_bits |= 0o111,
                    'X' => conditional_x = true,
                    's' => {
                        if ((who & 0o700) != 0) special_bits |= 0o4000;
                        if ((who & 0o070) != 0) special_bits |= 0o2000;
                    },
                    't' => special_bits |= 0o1000,
                    '+', '-', '=' => break,
                    else => return error.InvalidMode,
                }
            }
            try clauses.append(arena, .{
                .who_mask = who,
                .op = action,
                .perm_bits = perm_bits,
                .conditional_x = conditional_x,
                .special_bits = special_bits,
            });
        }
        if (!parsed_action) return error.InvalidMode;
    }
    if (clauses.items.len == 0) return error.InvalidMode;
    return .{ .symbolic = clauses.items };
}

fn apply_chmod_spec(spec: ChmodSpec, current: u16, is_dir: bool) u16 {
    return switch (spec) {
        .octal => |m| m,
        .symbolic => |clauses| blk: {
            var mode: u16 = current & 0o7777;
            for (clauses) |c| {
                var bits: u16 = (c.perm_bits & c.who_mask) | c.special_bits;
                if (c.conditional_x and (is_dir or (mode & 0o111) != 0)) {
                    bits |= (0o111 & c.who_mask);
                }
                switch (c.op) {
                    .add => mode |= bits,
                    .remove => mode &= ~bits,
                    .set => {
                        var clear_mask: u16 = c.who_mask;
                        if ((c.who_mask & 0o700) != 0) clear_mask |= 0o4000;
                        if ((c.who_mask & 0o070) != 0) clear_mask |= 0o2000;
                        if (c.who_mask == 0o777) clear_mask |= 0o1000;
                        mode = (mode & ~clear_mask) | bits;
                    },
                }
            }
            break :blk mode;
        },
    };
}

fn apply_permissions_on_path(
    io: std.Io,
    path: []const u8,
    spec: ChmodSpec,
    stat_info: std.Io.File.Stat,
) !void {
    const cwd = std.Io.Dir.cwd();
    const is_dir = stat_info.kind == .directory;
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        const cur_mode: u16 = @intCast(stat_info.permissions.toMode() & 0o7777);
        const next_mode = apply_chmod_spec(spec, cur_mode, is_dir);
        const perms = std.Io.File.Permissions.fromMode(@intCast(next_mode));
        if (is_dir) {
            var d = try cwd.openDir(io, path, .{});
            defer d.close(io);
            try d.setPermissions(io, perms);
        } else {
            var f = try cwd.openFile(io, path, .{});
            defer f.close(io);
            try f.setPermissions(io, perms);
        }
    } else if (comptime os_tag == .windows) {
        const cur_mode: u16 = if (stat_info.permissions.readOnly()) 0o444 else 0o644;
        const next_mode = apply_chmod_spec(spec, cur_mode, is_dir);
        const perms = stat_info.permissions.setReadOnly((next_mode & 0o222) == 0);
        if (is_dir) {
            var d = try cwd.openDir(io, path, .{});
            defer d.close(io);
            try d.setPermissions(io, perms);
        } else {
            var f = try cwd.openFile(io, path, .{});
            defer f.close(io);
            try f.setPermissions(io, perms);
        }
    }
}

fn exec_chmod(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    parsed: ParsedCall,
) LuaFailure![]const Value {
    if (parsed.operands.len < 2) {
        return finish_error(
            ev,
            .chmod,
            parsed,
            try ev.arena.print(
                "chmod: missing mode or path operand (usage: {s})",
                .{Op.chmod.usage()},
            ),
        );
    }
    const mode_str = parsed.operands[0];
    const spec = parse_chmod_spec(ev.arena, mode_str) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidMode => return eval.throw(ev, try ev.arena.print(
            "chmod: invalid mode '{s}' (use octal like 0755/644 or symbolic like +x, u+rw, go-w)",
            .{mode_str},
        )),
    };

    var targets: std.ArrayList(PathPlan) = .empty;
    for (parsed.operands[1..]) |raw| {
        const resolved = try resolve_and_guard(ev, io, base_dir, home_env, raw, .write);
        const st = lstat_opt(io, resolved) catch |err| {
            return finish_error(ev, .chmod, parsed, try ev.arena.print(
                "chmod: cannot stat '{s}': {s}",
                .{ raw, @errorName(err) },
            ));
        };
        const info = st orelse {
            return finish_error(ev, .chmod, parsed, try ev.arena.print(
                "chmod: cannot access '{s}': no such file or directory",
                .{raw},
            ));
        };
        if (info.kind == .sym_link) {
            const target_real = try canonical_target(ev.arena, io, resolved);
            try guard_path(ev, target_real, .write);
            const follow = stat_follow_opt(io, resolved) catch |err| {
                return finish_error(ev, .chmod, parsed, try ev.arena.print(
                    "chmod: cannot stat '{s}': {s}",
                    .{ raw, @errorName(err) },
                ));
            };
            if (follow == null) {
                return finish_error(ev, .chmod, parsed, try ev.arena.print(
                    "chmod: cannot operate on dangling symlink '{s}'",
                    .{raw},
                ));
            }
        } else if (info.kind == .directory and parsed.flags.recursive) {
            try guard_tree(ev, io, resolved, .write);
        }
        try targets.append(ev.arena, .{ .display = raw, .resolved = resolved });
    }

    var changed: std.ArrayList([]const u8) = .empty;
    if (parsed.dry) {
        for (targets.items) |t| try changed.append(ev.arena, t.display);
    } else {
        const call_idx = try codemode.before_git_effect(ev, "chmod");
        var failed = true;
        defer codemode.finish_git_effect(ev, call_idx, failed);
        const cwd = std.Io.Dir.cwd();
        for (targets.items) |t| {
            const st = (stat_follow_opt(io, t.resolved) catch |err| {
                const msg = try ev.arena.print(
                    "chmod: cannot stat '{s}': {s}",
                    .{ t.display, @errorName(err) },
                );
                return finish_error(ev, .chmod, parsed, msg);
            }) orelse {
                const msg = try ev.arena.print(
                    "chmod: cannot access '{s}': no such file or directory",
                    .{t.display},
                );
                return finish_error(ev, .chmod, parsed, msg);
            };
            apply_permissions_on_path(io, t.resolved, spec, st) catch |err| {
                const msg = try ev.arena.print(
                    "chmod: failed on '{s}': {s}",
                    .{ t.display, @errorName(err) },
                );
                return finish_error(ev, .chmod, parsed, msg);
            };
            try changed.append(ev.arena, t.display);

            if (st.kind == .directory and parsed.flags.recursive) {
                var stack: std.ArrayList(WalkFrame) = .empty;
                try stack.append(ev.arena, .{ .path = t.resolved, .depth = 0 });
                var visited: usize = 0;
                while (stack.items.len > 0) {
                    const frame = stack.pop().?;
                    if (frame.depth >= DEPTH_MAX) {
                        const msg = try ev.arena.print(
                            "chmod: directory depth limit ({d}) exceeded",
                            .{DEPTH_MAX},
                        );
                        return finish_error(ev, .chmod, parsed, msg);
                    }
                    var dir = cwd.openDir(io, frame.path, .{ .iterate = true }) catch |err| {
                        const msg = try ev.arena.print(
                            "chmod: failed to open '{s}': {s}",
                            .{ frame.path, @errorName(err) },
                        );
                        return finish_error(ev, .chmod, parsed, msg);
                    };
                    defer dir.close(io);
                    var it = dir.iterate();
                    while (true) {
                        const entry = (it.next(io) catch |err| {
                            const msg = try ev.arena.print(
                                "chmod: failed to read '{s}': {s}",
                                .{ frame.path, @errorName(err) },
                            );
                            return finish_error(ev, .chmod, parsed, msg);
                        }) orelse break;
                        visited += 1;
                        if (visited > ENTRIES_MAX) {
                            const msg = try ev.arena.print(
                                "chmod: entry limit ({d}) exceeded",
                                .{ENTRIES_MAX},
                            );
                            return finish_error(ev, .chmod, parsed, msg);
                        }
                        if (entry.kind == .sym_link) continue;
                        const child = try std.fs.path.join(ev.arena, &.{ frame.path, entry.name });
                        const cst = (lstat_opt(io, child) catch |err| {
                            const msg = try ev.arena.print(
                                "chmod: cannot stat '{s}': {s}",
                                .{ child, @errorName(err) },
                            );
                            return finish_error(ev, .chmod, parsed, msg);
                        }) orelse continue;
                        if (cst.kind == .sym_link) continue;
                        apply_permissions_on_path(io, child, spec, cst) catch |err| {
                            const msg = try ev.arena.print(
                                "chmod: failed on '{s}': {s}",
                                .{ child, @errorName(err) },
                            );
                            return finish_error(ev, .chmod, parsed, msg);
                        };
                        if (cst.kind == .directory) {
                            try stack.append(
                                ev.arena,
                                .{ .path = child, .depth = frame.depth + 1 },
                            );
                        }
                    }
                }
            }
        }
        failed = false;
    }

    const summary = try format_summary(
        ev.arena,
        .chmod,
        changed.items,
        parsed.dry,
        parsed.flags.verbose,
    );
    return finish_ok(ev, .chmod, parsed, changed.items, summary);
}

fn exec_ln(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    parsed: ParsedCall,
) LuaFailure![]const Value {
    if (parsed.operands.len < 2) {
        return finish_error(
            ev,
            .ln,
            parsed,
            try ev.arena.print("ln: missing target or link operand (usage: {s})", .{Op.ln.usage()}),
        );
    }
    const last_raw = parsed.operands[parsed.operands.len - 1];
    const sources = parsed.operands[0 .. parsed.operands.len - 1];
    const last_resolved = try resolve_and_guard(ev, io, base_dir, home_env, last_raw, .write);

    const last_stat = (if (parsed.flags.no_deref)
        lstat_opt(io, last_resolved)
    else
        stat_follow_opt(io, last_resolved)) catch |err| {
        return finish_error(ev, .ln, parsed, try ev.arena.print(
            "ln: cannot stat '{s}': {s}",
            .{ last_raw, @errorName(err) },
        ));
    };
    const dst_is_dir = !parsed.flags.no_target_dir and
        last_stat != null and last_stat.?.kind == .directory;

    if (sources.len > 1 and !dst_is_dir) {
        return finish_error(ev, .ln, parsed, try ev.arena.print(
            "ln: target '{s}' is not a directory",
            .{last_raw},
        ));
    }

    const LinkPlan = struct {
        target_raw: []const u8,
        target_resolved: []const u8,
        link_display: []const u8,
        link_resolved: []const u8,
        target_is_dir: bool,
    };

    var plans: std.ArrayList(LinkPlan) = .empty;
    for (sources) |src_raw| {
        if (src_raw.len == 0) {
            return eval.throw(ev, "ln: target must not be empty");
        }
        const link_display = if (dst_is_dir) blk: {
            const base = std.fs.path.basename(std.mem.trimEnd(u8, src_raw, "/\\"));
            break :blk try std.fs.path.join(ev.arena, &.{ last_raw, base });
        } else last_raw;
        const link_resolved = if (dst_is_dir) blk: {
            const base = std.fs.path.basename(std.mem.trimEnd(u8, src_raw, "/\\"));
            const joined = try std.fs.path.join(ev.arena, &.{ last_resolved, base });
            try guard_path(ev, joined, .write);
            break :blk try preserve_leaf_path(ev.arena, io, joined);
        } else last_resolved;

        const existing = lstat_opt(io, link_resolved) catch |err| {
            return finish_error(ev, .ln, parsed, try ev.arena.print(
                "ln: cannot stat '{s}': {s}",
                .{ link_display, @errorName(err) },
            ));
        };
        if (existing) |ex| {
            if (!parsed.flags.force) {
                return finish_error(ev, .ln, parsed, try ev.arena.print(
                    "ln: failed to create link '{s}': file exists (pass -f to replace)",
                    .{link_display},
                ));
            }
            if (ex.kind == .directory) {
                return finish_error(ev, .ln, parsed, try ev.arena.print(
                    "ln: cannot overwrite directory '{s}'",
                    .{link_display},
                ));
            }
        }

        if (parsed.flags.symbolic) {
            const link_parent = std.fs.path.dirname(link_resolved) orelse base_dir;
            const target_resolved = try platform_paths.tool_path(
                ev.arena,
                link_parent,
                home_env,
                src_raw,
            );
            try guard_path(ev, target_resolved, .read);
            const target_stat = stat_follow_opt(io, target_resolved) catch null;
            try plans.append(ev.arena, .{
                .target_raw = src_raw,
                .target_resolved = target_resolved,
                .link_display = link_display,
                .link_resolved = link_resolved,
                .target_is_dir = target_stat != null and target_stat.?.kind == .directory,
            });
        } else {
            const src_resolved = try resolve_and_guard(ev, io, base_dir, home_env, src_raw, .read);
            try guard_path(ev, src_resolved, .write);
            const src_stat = (lstat_opt(io, src_resolved) catch |err| {
                return finish_error(ev, .ln, parsed, try ev.arena.print(
                    "ln: cannot stat '{s}': {s}",
                    .{ src_raw, @errorName(err) },
                ));
            }) orelse {
                return finish_error(ev, .ln, parsed, try ev.arena.print(
                    "ln: failed to access '{s}': no such file or directory",
                    .{src_raw},
                ));
            };
            if (src_stat.kind == .directory) {
                return finish_error(ev, .ln, parsed, try ev.arena.print(
                    "ln: '{s}': hard link not allowed for directory (use -s for symbolic link)",
                    .{src_raw},
                ));
            }
            try plans.append(ev.arena, .{
                .target_raw = src_raw,
                .target_resolved = src_resolved,
                .link_display = link_display,
                .link_resolved = link_resolved,
                .target_is_dir = false,
            });
        }
    }

    var created: std.ArrayList([]const u8) = .empty;
    if (parsed.dry) {
        for (plans.items) |p| try created.append(ev.arena, p.link_display);
    } else {
        const call_idx = try codemode.before_git_effect(ev, "ln");
        var failed = true;
        defer codemode.finish_git_effect(ev, call_idx, failed);
        const cwd = std.Io.Dir.cwd();
        for (plans.items) |p| {
            if (parsed.flags.force) {
                if (lstat_opt(io, p.link_resolved) catch null) |_| {
                    cwd.deleteFile(io, p.link_resolved) catch |err| {
                        const msg = try ev.arena.print(
                            "ln: cannot replace '{s}': {s}",
                            .{ p.link_display, @errorName(err) },
                        );
                        return finish_error(ev, .ln, parsed, msg);
                    };
                }
            }
            if (parsed.flags.symbolic) {
                cwd.symLink(
                    io,
                    p.target_raw,
                    p.link_resolved,
                    .{ .is_directory = p.target_is_dir },
                ) catch |err| {
                    const msg = try ev.arena.print(
                        "ln: cannot create symlink '{s}' -> '{s}': {s}",
                        .{ p.link_display, p.target_raw, @errorName(err) },
                    );
                    return finish_error(ev, .ln, parsed, msg);
                };
            } else {
                cwd.hardLink(p.target_resolved, cwd, p.link_resolved, io, .{}) catch |err| {
                    const msg = try ev.arena.print(
                        "ln: cannot create hard link '{s}' -> '{s}': {s}",
                        .{ p.link_display, p.target_raw, @errorName(err) },
                    );
                    return finish_error(ev, .ln, parsed, msg);
                };
            }
            try created.append(ev.arena, p.link_display);
        }
        failed = false;
    }

    const summary = try format_summary(
        ev.arena,
        .ln,
        created.items,
        parsed.dry,
        parsed.flags.verbose,
    );
    return finish_ok(ev, .ln, parsed, created.items, summary);
}

fn exec_touch(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    parsed: ParsedCall,
) LuaFailure![]const Value {
    var plans: std.ArrayList(PathPlan) = .empty;
    for (parsed.operands) |raw| {
        const resolved = try resolve_and_guard(ev, io, base_dir, home_env, raw, .write);
        const st = lstat_opt(io, resolved) catch |err| {
            return finish_error(ev, .touch, parsed, try ev.arena.print(
                "touch: cannot stat '{s}': {s}",
                .{ raw, @errorName(err) },
            ));
        };
        if (st) |info| {
            if (info.kind == .sym_link) {
                const target_real = try canonical_target(ev.arena, io, resolved);
                try guard_path(ev, target_real, .write);
            }
        }
        try plans.append(ev.arena, .{ .display = raw, .resolved = resolved });
    }

    var touched: std.ArrayList([]const u8) = .empty;
    if (parsed.dry) {
        for (plans.items) |p| {
            if (parsed.flags.no_create) {
                const exists = (stat_follow_opt(io, p.resolved) catch null) != null;
                if (!exists) continue;
            }
            try touched.append(ev.arena, p.display);
        }
    } else {
        const call_idx = try codemode.before_git_effect(ev, "touch");
        var failed = true;
        defer codemode.finish_git_effect(ev, call_idx, failed);
        const cwd = std.Io.Dir.cwd();
        for (plans.items) |p| {
            const st = stat_follow_opt(io, p.resolved) catch |err| {
                const msg = try ev.arena.print(
                    "touch: cannot stat '{s}': {s}",
                    .{ p.display, @errorName(err) },
                );
                return finish_error(ev, .touch, parsed, msg);
            };
            if (st != null) {
                cwd.setTimestampsNow(io, p.resolved, .{}) catch |err| {
                    const msg = try ev.arena.print(
                        "touch: cannot update timestamps on '{s}': {s}",
                        .{ p.display, @errorName(err) },
                    );
                    return finish_error(ev, .touch, parsed, msg);
                };
                try touched.append(ev.arena, p.display);
            } else if (!parsed.flags.no_create) {
                var f = cwd.createFile(io, p.resolved, .{ .truncate = false }) catch |err| {
                    const msg = try ev.arena.print(
                        "touch: cannot create '{s}': {s}",
                        .{ p.display, @errorName(err) },
                    );
                    return finish_error(ev, .touch, parsed, msg);
                };
                f.close(io);
                try touched.append(ev.arena, p.display);
            }
        }
        failed = false;
    }

    const summary = try format_summary(
        ev.arena,
        .touch,
        touched.items,
        parsed.dry,
        parsed.flags.verbose,
    );
    return finish_ok(ev, .touch, parsed, touched.items, summary);
}

fn format_summary(
    arena: Allocator,
    op: Op,
    paths: []const []const u8,
    dry: bool,
    verbose: bool,
) Allocator.Error![]const u8 {
    const prefix = if (dry) "[dry] " else "";
    if (paths.len == 0) {
        return arena.print("{s}{s}: 0 paths", .{ prefix, op.name() });
    }
    if (paths.len == 1) {
        return arena.print("{s}{s}: {s}", .{ prefix, op.name(), paths[0] });
    }
    if (verbose) {
        const joined = try std.mem.join(arena, ", ", paths);
        return arena.print("{s}{s}: {d} paths ({s})", .{ prefix, op.name(), paths.len, joined });
    }
    return arena.print("{s}{s}: {d} paths ({s}, ...)", .{ prefix, op.name(), paths.len, paths[0] });
}

fn finish_ok(
    ev: *Eval,
    op: Op,
    parsed: ParsedCall,
    paths: []const []const u8,
    text: []const u8,
) LuaFailure![]const Value {
    if (parsed.expect == .fail) {
        return eval.throw(ev, try ev.arena.print(
            "{s}: expected failure (expect=\"fail\"), but succeeded: {s}",
            .{ op.name(), text },
        ));
    }
    const out = try value.new_table(&ev.o, ev.arena, 8, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(true));
    try value.raw_set_str(&ev.o, ev.arena, out, "op", try value.str_copy(&ev.o, ev.arena, op.name()));
    const list = try value.new_table(&ev.o, ev.arena, paths.len, .array);
    for (paths, 0..) |p, i| {
        try value.raw_set(
            &ev.o,
            ev.arena,
            list,
            value.int_value(@intCast(i + 1)),
            try value.str_copy(&ev.o, ev.arena, p),
        );
    }
    try value.raw_set_str(&ev.o, ev.arena, out, "paths", value.table_value(list));
    try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(@intCast(paths.len)));
    try value.raw_set_str(&ev.o, ev.arena, out, "dry", value.bool_value(parsed.dry));
    try value.raw_set_str(&ev.o, ev.arena, out, "text", try value.str_copy(&ev.o, ev.arena, text));
    return lib.ret1(ev, helpers.text_result(ev, out));
}

fn finish_error(
    ev: *Eval,
    op: Op,
    parsed: ParsedCall,
    msg: []const u8,
) LuaFailure![]const Value {
    if (parsed.expect == .ok) return eval.throw(ev, msg);
    const out = try value.new_table(&ev.o, ev.arena, 8, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(false));
    try value.raw_set_str(&ev.o, ev.arena, out, "op", try value.str_copy(&ev.o, ev.arena, op.name()));
    const list = try value.new_table(&ev.o, ev.arena, 0, .array);
    try value.raw_set_str(&ev.o, ev.arena, out, "paths", value.table_value(list));
    try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(0));
    try value.raw_set_str(&ev.o, ev.arena, out, "dry", value.bool_value(parsed.dry));
    try value.raw_set_str(&ev.o, ev.arena, out, "error", try value.str_copy(&ev.o, ev.arena, msg));
    try value.raw_set_str(&ev.o, ev.arena, out, "text", try value.str_copy(&ev.o, ev.arena, msg));
    return lib.ret1(ev, helpers.text_result(ev, out));
}

const testing = std.testing;

test "fs_ops: ancestor and dangerous root/Windows/UNC path guards" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect(is_ancestor_path("/tmp/a", "/tmp/a/b"));
    try testing.expect(is_ancestor_path("/tmp/a/", "/tmp/a/b/c"));
    try testing.expect(is_ancestor_path("/tmp/a", "/tmp/a"));
    try testing.expect(!is_ancestor_path("/tmp/a", "/tmp/ab"));
    try testing.expect(try is_dangerous_rm_target(a, testing.io, "/", "/proj", "/home/u"));
    try testing.expect(try is_dangerous_rm_target(a, testing.io, "C:\\", "/proj", "/home/u"));
    try testing.expect(try is_dangerous_rm_target(a, testing.io, "\\\\?\\C:\\", "/proj", "/home/u"));
    try testing.expect(try is_dangerous_rm_target(a, testing.io, "\\\\server\\share", "/proj", "/home/u"));
    try testing.expect(try is_dangerous_rm_target(a, testing.io, "/proj", "/proj", "/home/u"));
    try testing.expect(try is_dangerous_rm_target(a, testing.io, "/home/u", "/proj", "/home/u"));
    try testing.expect(!try is_dangerous_rm_target(a, testing.io, "/proj/sub/file.txt", "/proj", "/home/u"));
}
