//! Native cross-platform utility builtins (`du{}`, `sha256{}`, `which{}`, `diff{}`, `tar{}`,
//! `unzip{}`) for codemode.
//! Accepts git-style argv tables (`du{"-s","."}`, `sha256{"a.bin"}`, `which{"zig","rg"}`,
//! `diff{"-u","a","b"}`, `tar{"-tzf","a.tar.gz"}`, `unzip{"-l","a.zip"}`, or
//! `{args={...}, dir?, dry?, expect?, always?}`) and executes directly via Zig stdlib under
//! Ymir's PolicyGate and sandbox checks.
const std = @import("std");
const Allocator = std.mem.Allocator;
const os_tag = @import("builtin").os.tag;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const lib = @import("../lua/lib.zig");
const platform_paths = @import("../platform/paths.zig");
const line_diff = @import("../harness/line_diff.zig");
const codemode = @import("codemode.zig");
const fs_ops = @import("fs_ops.zig");
const helpers = @import("helpers.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const LuaFailure = value.Error;
const Expect = fs_ops.Expect;

const ARGS_MAX: usize = 256;
const DEPTH_MAX: usize = 64;
const DU_ENTRIES_MAX: usize = 500_000;
const ARCHIVE_ENTRIES_MAX: usize = 50_000;
const EXTRACT_BYTES_MAX: u64 = 512 * 1024 * 1024;
const DIFF_FILE_MAX: usize = 8 * 1024 * 1024;
const TEXT_LINES_MAX: usize = 200;

pub const Op = enum {
    du,
    sha256,
    which,
    diff,
    tar,
    unzip,

    pub fn name(op: Op) []const u8 {
        return @tagName(op);
    }

    pub fn usage(op: Op) []const u8 {
        return switch (op) {
            .du => "du{\"-s\", \"src\"} | du{\"-d\", \"1\", \".\"} | du{args={...}, dir?, expect?}",
            .sha256 => "sha256{\"file1\", \"file2\"} | " ++
                "sha256{\"-c\", \"sums.txt\"} | sha256{text=\"...\"}",
            .which => "which{\"zig\", \"rg\", \"git\"} | which{\"-a\", \"zig\"}",
            .diff => "diff{\"-u\", \"a.txt\", \"b.txt\"} | diff{\"-q\", \"a\", \"b\"}",
            .tar => "tar{\"-tzf\", \"a.tar.gz\"} | " ++
                "tar{\"-xf\", \"a.tar.gz\", \"-C\", \"out\"} | " ++
                "tar{\"-cf\", \"out.tar\", \"src\"}",
            .unzip => "unzip{\"-l\", \"a.zip\"} | unzip{\"a.zip\", \"-d\", \"out\"}",
        };
    }
};

const RawCall = struct {
    argv: []const []const u8 = &.{},
    dir: []const u8 = "",
    dry: bool = false,
    expect: Expect = .ok,
    text_input: ?[]const u8 = null,
    named_paths: []const []const u8 = &.{},
    has_named_operands: bool = false,
    // which / du
    opt_all: bool = false,
    opt_depth: ?usize = null,
    opt_summarize: bool = false,
    opt_human: bool = false,
    opt_excludes: []const []const u8 = &.{},
    // sha256
    opt_check: bool = false,
    opt_check_file: ?[]const u8 = null,
    opt_expected_hash: ?[]const u8 = null,
    // diff
    opt_a: ?[]const u8 = null,
    opt_b: ?[]const u8 = null,
    opt_a_text: ?[]const u8 = null,
    opt_b_text: ?[]const u8 = null,
    opt_context: ?u32 = null,
    opt_brief: bool = false,
    opt_ignore_all_space: bool = false,
    opt_ignore_space_change: bool = false,
    opt_ignore_case: bool = false,
    // tar / unzip
    opt_file: ?[]const u8 = null,
    opt_dest: ?[]const u8 = null,
    opt_list: bool = false,
    opt_extract: bool = false,
    opt_create: bool = false,
    opt_gzip: ?bool = null,
    opt_keep_old: bool = false,
    opt_strip: ?u32 = null,
    opt_verbose: bool = false,
    opt_overwrite: bool = false,
    opt_never_overwrite: bool = false,
    opt_quiet: bool = false,
};

pub fn run_lua(
    ev: *Eval,
    op: Op,
    args: []const Value,
    root: []const u8,
    path_env: []const u8,
    home_env: []const u8,
    io_opt: ?std.Io,
) LuaFailure![]const Value {
    if (op == .tar or op == .unzip) try eval.check_tainted_args(ev, args);
    const raw = try parse_raw_call(ev, op, args);
    const io = io_opt orelse return finish_err(
        ev,
        op,
        raw.expect,
        try ev.arena.print("{s}: no file access in this run", .{op.name()}),
    );

    return switch (op) {
        .which => exec_which(ev, io, root, path_env, home_env, raw),
        .du => exec_du(ev, io, root, home_env, raw),
        .sha256 => exec_sha256(ev, io, root, home_env, raw),
        .diff => exec_diff(ev, io, root, home_env, raw),
        .tar => exec_tar(ev, io, root, home_env, raw),
        .unzip => exec_unzip(ev, io, root, home_env, raw),
    };
}

fn valid_fields_hint(op: Op) []const u8 {
    return switch (op) {
        .which => "args, dir, expect, always, cmd, cmds, all",
        .du => "args, dir, expect, always, path, paths, depth, summarize, human, all, exclude",
        .sha256 => "args, dir, expect, always, path, paths, check, text",
        .diff => "args, dir, expect, always, a, b, a_text, b_text, text, " ++
            "context, brief, ignore_space, ignore_all_space, ignore_case",
        .tar => "args, dir, dry, expect, always, file, list, extract, create, " ++
            "path, paths, dest, strip, gzip, keep_old, verbose",
        .unzip => "args, dir, dry, expect, always, file, list, extract, dest, " ++
            "overwrite, never_overwrite, quiet, path, paths",
    };
}

fn parse_raw_call(ev: *Eval, op: Op, args: []const Value) LuaFailure!RawCall {
    if (args.len == 0) {
        if (op == .du) return .{};
        return eval.throw(ev, try ev.arena.print("{s}: expects an argument table ({s})", .{
            op.name(),
            op.usage(),
        }));
    }

    var argv: std.ArrayList([]const u8) = .empty;
    var named_paths: std.ArrayList([]const u8) = .empty;
    var opt_excludes: std.ArrayList([]const u8) = .empty;
    var res: RawCall = .{};

    if (args[0].kind == .string or args[0].kind == .int) {
        for (args) |arg| {
            try append_argv_value(ev, op, &argv, arg, 0);
        }
        res.argv = argv.items;
        return res;
    }

    if (args[0].kind != .table) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "{s}: expects an argument table ({s})",
                .{ op.name(), op.usage() },
            ),
        );
    }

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
        text,
        path,
        paths,
        cmd,
        cmds,
        all,
        depth,
        summarize,
        human,
        exclude,
        check,
        a,
        b,
        a_text,
        b_text,
        context,
        brief,
        ignore_space,
        ignore_all_space,
        ignore_case,
        file,
        dest,
        list,
        extract,
        create,
        gzip,
        keep_old,
        strip,
        verbose,
        overwrite,
        never_overwrite,
        quiet,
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
        const f = std.meta.stringToEnum(Field, field) orelse {
            return eval.throw(ev, try ev.arena.print(
                "{s}: unknown field '{s}' (valid fields: {s}; or pass argv strings like {s})",
                .{ op.name(), field, valid_fields_hint(op), op.usage() },
            ));
        };
        switch (f) {
            .args => {
                has_named_args = true;
                if (v.kind != .table) {
                    return eval.throw(
                        ev,
                        try ev.arena.print("{s}: args must be a string list", .{op.name()}),
                    );
                }
                try collect_strings(ev, op, v.u.t, &argv);
            },
            .dir => {
                if (v.kind != .string) return eval.throw(
                    ev,
                    try ev.arena.print("{s}: dir must be a string", .{op.name()}),
                );
                res.dir = value.as_str(&ev.o, v);
            },
            .dry => {
                if (v.kind != .bool) return eval.throw(
                    ev,
                    try ev.arena.print("{s}: dry must be a boolean", .{op.name()}),
                );
                res.dry = v.u.b;
            },
            .expect => {
                if (v.kind != .string) {
                    return eval.throw(
                        ev,
                        try ev.arena.print(
                            "{s}: expect must be 'ok', 'any', or 'fail'",
                            .{op.name()},
                        ),
                    );
                }
                res.expect = std.meta.stringToEnum(Expect, value.as_str(&ev.o, v)) orelse {
                    return eval.throw(ev, try ev.arena.print(
                        "{s}: unknown expect '{s}' (valid: ok, any, fail)",
                        .{ op.name(), value.as_str(&ev.o, v) },
                    ));
                };
            },
            .always => {
                if (v.kind != .bool) return eval.throw(
                    ev,
                    try ev.arena.print("{s}: always must be a boolean", .{op.name()}),
                );
            },
            .text => {
                if (op != .sha256 and op != .diff) return bad_field(ev, op, field);
                if (v.kind != .string) return eval.throw(
                    ev,
                    try ev.arena.print("{s}: text must be a string", .{op.name()}),
                );
                res.text_input = value.as_str(&ev.o, v);
            },
            .path, .paths => {
                if (op != .du and op != .sha256 and op != .tar and op != .unzip) {
                    return bad_field(ev, op, field);
                }
                res.has_named_operands = true;
                try collect_str_or_list(ev, op, field, v, &named_paths);
            },
            .cmd, .cmds => {
                if (op != .which) return bad_field(ev, op, field);
                res.has_named_operands = true;
                try collect_str_or_list(ev, op, field, v, &named_paths);
            },
            .all => {
                if (op != .which and op != .du) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(
                    ev,
                    try ev.arena.print("{s}: all must be a boolean", .{op.name()}),
                );
                res.opt_all = v.u.b;
            },
            .depth => {
                if (op != .du) return bad_field(ev, op, field);
                if (v.kind != .int or v.u.i < 0) {
                    return eval.throw(ev, "du: depth must be a non-negative integer");
                }
                res.opt_depth = @intCast(v.u.i);
            },
            .summarize => {
                if (op != .du) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "du: summarize must be a boolean");
                res.opt_summarize = v.u.b;
            },
            .human => {
                if (op != .du) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "du: human must be a boolean");
                res.opt_human = v.u.b;
            },
            .exclude => {
                if (op != .du) return bad_field(ev, op, field);
                try collect_str_or_list(ev, op, field, v, &opt_excludes);
            },
            .check => {
                if (op != .sha256) return bad_field(ev, op, field);
                if (v.kind == .bool) {
                    res.opt_check = v.u.b;
                } else if (v.kind == .string) {
                    const s = value.as_str(&ev.o, v);
                    if (is_sha256_hex(s)) {
                        res.opt_expected_hash = s;
                    } else {
                        res.opt_check = true;
                        res.opt_check_file = s;
                        res.has_named_operands = true;
                    }
                } else {
                    return eval.throw(
                        ev,
                        "sha256: check must be a boolean, 64-hex expected hash, " ++
                            "or checksum file path",
                    );
                }
            },
            .a => {
                if (op != .diff) return bad_field(ev, op, field);
                if (v.kind != .string) return eval.throw(ev, "diff: a must be a file path string");
                res.opt_a = value.as_str(&ev.o, v);
                res.has_named_operands = true;
            },
            .b => {
                if (op != .diff) return bad_field(ev, op, field);
                if (v.kind != .string) return eval.throw(ev, "diff: b must be a file path string");
                res.opt_b = value.as_str(&ev.o, v);
                res.has_named_operands = true;
            },
            .a_text => {
                if (op != .diff) return bad_field(ev, op, field);
                if (v.kind != .string) return eval.throw(ev, "diff: a_text must be a string");
                res.opt_a_text = value.as_str(&ev.o, v);
                res.has_named_operands = true;
            },
            .b_text => {
                if (op != .diff) return bad_field(ev, op, field);
                if (v.kind != .string) return eval.throw(ev, "diff: b_text must be a string");
                res.opt_b_text = value.as_str(&ev.o, v);
                res.has_named_operands = true;
            },
            .context => {
                if (op != .diff) return bad_field(ev, op, field);
                if (v.kind != .int or v.u.i < 0) {
                    return eval.throw(ev, "diff: context must be a non-negative integer");
                }
                res.opt_context = @intCast(@min(v.u.i, @as(i64, line_diff.LINES_MAX)));
            },
            .brief => {
                if (op != .diff) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "diff: brief must be a boolean");
                res.opt_brief = v.u.b;
            },
            .ignore_space => {
                if (op != .diff) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "diff: ignore_space must be a boolean");
                res.opt_ignore_space_change = v.u.b;
            },
            .ignore_all_space => {
                if (op != .diff) return bad_field(ev, op, field);
                if (v.kind != .bool) {
                    return eval.throw(ev, "diff: ignore_all_space must be a boolean");
                }
                res.opt_ignore_all_space = v.u.b;
            },
            .ignore_case => {
                if (op != .diff) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "diff: ignore_case must be a boolean");
                res.opt_ignore_case = v.u.b;
            },
            .file => {
                if (op != .tar and op != .unzip) return bad_field(ev, op, field);
                if (v.kind != .string) return eval.throw(
                    ev,
                    try ev.arena.print("{s}: file must be a string", .{op.name()}),
                );
                res.opt_file = value.as_str(&ev.o, v);
                res.has_named_operands = true;
            },
            .dest => {
                if (op != .tar and op != .unzip) return bad_field(ev, op, field);
                if (v.kind != .string) return eval.throw(
                    ev,
                    try ev.arena.print("{s}: dest must be a string", .{op.name()}),
                );
                res.opt_dest = value.as_str(&ev.o, v);
            },
            .list => {
                if (op != .tar and op != .unzip) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(
                    ev,
                    try ev.arena.print("{s}: list must be a boolean", .{op.name()}),
                );
                res.opt_list = v.u.b;
            },
            .extract => {
                if (op != .tar and op != .unzip) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(
                    ev,
                    try ev.arena.print("{s}: extract must be a boolean", .{op.name()}),
                );
                res.opt_extract = v.u.b;
            },
            .create => {
                if (op != .tar) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "tar: create must be a boolean");
                res.opt_create = v.u.b;
            },
            .gzip => {
                if (op != .tar) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "tar: gzip must be a boolean");
                res.opt_gzip = v.u.b;
            },
            .keep_old => {
                if (op != .tar) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "tar: keep_old must be a boolean");
                res.opt_keep_old = v.u.b;
            },
            .strip => {
                if (op != .tar) return bad_field(ev, op, field);
                if (v.kind != .int or v.u.i < 0) {
                    return eval.throw(ev, "tar: strip must be a non-negative integer");
                }
                res.opt_strip = @intCast(@min(v.u.i, @as(i64, std.math.maxInt(u32))));
            },
            .verbose => {
                if (op != .tar) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "tar: verbose must be a boolean");
                res.opt_verbose = v.u.b;
            },
            .overwrite => {
                if (op != .unzip) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "unzip: overwrite must be a boolean");
                res.opt_overwrite = v.u.b;
            },
            .never_overwrite => {
                if (op != .unzip) return bad_field(ev, op, field);
                if (v.kind != .bool) {
                    return eval.throw(ev, "unzip: never_overwrite must be a boolean");
                }
                res.opt_never_overwrite = v.u.b;
            },
            .quiet => {
                if (op != .unzip) return bad_field(ev, op, field);
                if (v.kind != .bool) return eval.throw(ev, "unzip: quiet must be a boolean");
                res.opt_quiet = v.u.b;
            },
        }
    }
    if (has_named_args and has_positional) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "{s}: do not mix positional argv strings with args={{...}}",
                .{op.name()},
            ),
        );
    }
    if (res.has_named_operands and has_named_args) {
        return eval.throw(ev, try ev.arena.print(
            "{s}: do not mix named operand fields with args={{...}}",
            .{op.name()},
        ));
    }
    if (has_positional) {
        try collect_strings(ev, op, tbl, &argv);
    }

    res.argv = argv.items;
    res.named_paths = named_paths.items;
    res.opt_excludes = opt_excludes.items;
    return res;
}

fn bad_field(ev: *Eval, op: Op, field: []const u8) LuaFailure {
    return eval.throw(ev, try ev.arena.print(
        "{s}: unknown field '{s}' (valid fields: {s}; or pass argv strings like {s})",
        .{ op.name(), field, valid_fields_hint(op), op.usage() },
    ));
}

fn append_argv_value(
    ev: *Eval,
    op: Op,
    out: *std.ArrayList([]const u8),
    v: Value,
    index_1based: i64,
) LuaFailure!void {
    if (out.items.len >= ARGS_MAX) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "{s}: too many arguments (max {d})",
                .{ op.name(), ARGS_MAX },
            ),
        );
    }
    if (v.kind == .string) {
        try out.append(ev.arena, value.as_str(&ev.o, v));
        return;
    }
    if (v.kind == .int) {
        try out.append(ev.arena, try ev.arena.print("{d}", .{v.u.i}));
        return;
    }
    if (index_1based > 0) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "{s}: argv[{d}] must be a string or integer",
                .{ op.name(), index_1based },
            ),
        );
    }
    return eval.throw(
        ev,
        try ev.arena.print("{s}: argv entries must be strings or integers", .{op.name()}),
    );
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
            return eval.throw(
                ev,
                try ev.arena.print(
                    "{s}: too many arguments (max {d})",
                    .{ op.name(), ARGS_MAX },
                ),
            );
        }
        try out.append(ev.arena, value.as_str(&ev.o, v));
        return;
    }
    if (v.kind == .table) {
        try collect_strings(ev, op, v.u.t, out);
        return;
    }
    return eval.throw(
        ev,
        try ev.arena.print("{s}: {s} must be a string or string list", .{ op.name(), field }),
    );
}

fn collect_strings(
    ev: *Eval,
    op: Op,
    tbl: TableId,
    out: *std.ArrayList([]const u8),
) LuaFailure!void {
    var i: i64 = 1;
    while (i <= @as(i64, @intCast(ARGS_MAX)) + 1) : (i += 1) {
        const v = value.raw_get(&ev.o, tbl, value.int_value(i));
        if (v.kind == .nil) break;
        try append_argv_value(ev, op, out, v, i);
    }
}

fn is_sha256_hex(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

fn ends_with_gzip_ext(path: []const u8) bool {
    const suffixes = [_][]const u8{ ".tar.gz", ".tgz", ".gz" };
    for (suffixes) |sfx| {
        if (path.len >= sfx.len and std.ascii.eqlIgnoreCase(path[path.len - sfx.len ..], sfx)) {
            return true;
        }
    }
    return false;
}

fn finish_err(ev: *Eval, op: Op, expect: Expect, msg: []const u8) LuaFailure![]const Value {
    if (expect == .ok) return eval.throw(ev, msg);
    const out = try value.new_table(&ev.o, ev.arena, 12, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(false));
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        out,
        "op",
        try value.str_copy(&ev.o, ev.arena, op.name()),
    );
    try value.raw_set_str(&ev.o, ev.arena, out, "error", try value.str_copy(&ev.o, ev.arena, msg));
    try value.raw_set_str(&ev.o, ev.arena, out, "text", try value.str_copy(&ev.o, ev.arena, msg));
    switch (op) {
        .du => {
            const empty_entries = try value.new_table(&ev.o, ev.arena, 0, .array);
            try value.raw_set_str(&ev.o, ev.arena, out, "total_bytes", value.int_value(0));
            try set_str(ev, out, "human", "0 B");
            try value.raw_set_str(
                &ev.o,
                ev.arena,
                out,
                "entries",
                value.table_value(empty_entries),
            );
            try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(0));
            try value.raw_set_str(&ev.o, ev.arena, out, "truncated", value.bool_value(false));
        },
        .sha256 => {
            const empty_entries = try value.new_table(&ev.o, ev.arena, 0, .array);
            try value.raw_set_str(
                &ev.o,
                ev.arena,
                out,
                "entries",
                value.table_value(empty_entries),
            );
            try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(0));
        },
        .which => {
            const empty_paths = try value.new_table(&ev.o, ev.arena, 0, .array);
            const empty_entries = try value.new_table(&ev.o, ev.arena, 0, .array);
            try value.raw_set_str(&ev.o, ev.arena, out, "found", value.bool_value(false));
            try value.raw_set_str(&ev.o, ev.arena, out, "paths", value.table_value(empty_paths));
            try value.raw_set_str(
                &ev.o,
                ev.arena,
                out,
                "entries",
                value.table_value(empty_entries),
            );
            try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(0));
        },
        .diff => {
            try value.raw_set_str(&ev.o, ev.arena, out, "changed", value.bool_value(false));
            try value.raw_set_str(&ev.o, ev.arena, out, "equal", value.bool_value(true));
            try value.raw_set_str(&ev.o, ev.arena, out, "binary", value.bool_value(false));
            try value.raw_set_str(&ev.o, ev.arena, out, "added", value.int_value(0));
            try value.raw_set_str(&ev.o, ev.arena, out, "removed", value.int_value(0));
            try set_str(ev, out, "patch", "");
        },
        .tar => {
            const empty_entries = try value.new_table(&ev.o, ev.arena, 0, .array);
            try set_str(ev, out, "mode", "list");
            try value.raw_set_str(
                &ev.o,
                ev.arena,
                out,
                "entries",
                value.table_value(empty_entries),
            );
            try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(0));
            try value.raw_set_str(&ev.o, ev.arena, out, "total_bytes", value.int_value(0));
            try value.raw_set_str(&ev.o, ev.arena, out, "dry", value.bool_value(false));
        },
        .unzip => {
            const empty_entries = try value.new_table(&ev.o, ev.arena, 0, .array);
            try set_str(ev, out, "mode", "list");
            try value.raw_set_str(
                &ev.o,
                ev.arena,
                out,
                "entries",
                value.table_value(empty_entries),
            );
            try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(0));
            try value.raw_set_str(&ev.o, ev.arena, out, "total_bytes", value.int_value(0));
            try value.raw_set_str(&ev.o, ev.arena, out, "dry", value.bool_value(false));
        },
    }
    return lib.ret1(ev, helpers.text_result(ev, out));
}

/// Iterative glob matcher supporting `*` and `?` (no recursion, bounded linear/quadratic).
fn matches_glob(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;
    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            pi += 1;
            star_ti = ti;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while (pi < pattern.len and pattern[pi] == '*') : (pi += 1) {}
    return pi == pattern.len;
}

fn matches_archive_filter(filters: []const []const u8, entry_rel: []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |raw_f| {
        const f = std.mem.trim(u8, raw_f, "/");
        if (f.len == 0) return true;
        if (std.mem.eql(u8, entry_rel, f)) return true;
        if (entry_rel.len > f.len and std.mem.startsWith(u8, entry_rel, f) and
            entry_rel[f.len] == '/') return true;
        if (std.mem.findAny(u8, f, "*?") != null and matches_glob(f, entry_rel)) return true;
    }
    return false;
}

fn matches_du_exclude(
    excludes: []const []const u8,
    basename: []const u8,
    rel_path: []const u8,
) bool {
    for (excludes) |pat| {
        if (pat.len == 0) continue;
        if (matches_glob(pat, basename) or matches_glob(pat, rel_path)) return true;
    }
    return false;
}

fn set_str(ev: *Eval, tbl: TableId, key: []const u8, val: []const u8) Allocator.Error!void {
    try value.raw_set_str(&ev.o, ev.arena, tbl, key, try value.str_copy(&ev.o, ev.arena, val));
}

fn push_str(ev: *Eval, arr: TableId, idx_1based: usize, val: []const u8) Allocator.Error!void {
    try value.raw_set(
        &ev.o,
        ev.arena,
        arr,
        value.int_value(@intCast(idx_1based)),
        try value.str_copy(&ev.o, ev.arena, val),
    );
}

fn format_human_bytes(arena: Allocator, bytes: u64) Allocator.Error![]const u8 {
    if (bytes < 1024) return arena.print("{d} B", .{bytes});
    const units = [_][]const u8{ "KiB", "MiB", "GiB", "TiB" };
    var val: f64 = @as(f64, @floatFromInt(bytes)) / 1024.0;
    var unit_idx: usize = 0;
    while (val >= 1024.0 and unit_idx + 1 < units.len) {
        val /= 1024.0;
        unit_idx += 1;
    }
    return arena.print("{d:.1} {s}", .{ val, units[unit_idx] });
}

// ============================================================================
// 1. which{}
// ============================================================================

fn exec_which(
    ev: *Eval,
    io: std.Io,
    root: []const u8,
    path_env: []const u8,
    home_env: []const u8,
    raw: RawCall,
) LuaFailure![]const Value {
    var find_all = raw.opt_all;
    var names: std.ArrayList([]const u8) = .empty;
    for (raw.named_paths) |p| {
        if (p.len > 0) try names.append(ev.arena, p);
    }
    var pos_names: usize = 0;
    var stop_flags = false;
    for (raw.argv) |tok| {
        if (!stop_flags and std.mem.eql(u8, tok, "--")) {
            stop_flags = true;
            continue;
        }
        if (!stop_flags and tok.len >= 2 and tok[0] == '-') {
            if (std.mem.eql(u8, tok, "-a") or std.mem.eql(u8, tok, "--all")) {
                find_all = true;
                continue;
            }
            return eval.throw(
                ev,
                try ev.arena.print(
                    "which: unsupported flag '{s}' (supported: -a/--all)",
                    .{tok},
                ),
            );
        }
        if (tok.len > 0) {
            pos_names += 1;
            try names.append(ev.arena, tok);
        }
    }
    if (raw.named_paths.len > 0 and pos_names > 0) {
        return eval.throw(ev, "which: do not mix cmd/cmds with positional command names");
    }
    if (names.items.len == 0) {
        return finish_err(
            ev,
            .which,
            raw.expect,
            "which: missing command name (usage: which{\"zig\", \"rg\"})",
        );
    }

    const base_dir = if (raw.dir.len > 0 or root.len > 0)
        try fs_ops.resolve_base_dir(ev, root, home_env, raw.dir)
    else
        "";

    const entries_tbl = try value.new_table(&ev.o, ev.arena, names.items.len, .array);
    const all_paths_tbl = try value.new_table(&ev.o, ev.arena, names.items.len, .array);
    var all_paths_len: usize = 0;
    var first_found: ?[]const u8 = null;
    var all_found = true;
    var lines: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;

    for (names.items, 0..) |cmd_name, i| {
        var matches: std.ArrayList([]const u8) = .empty;
        try find_on_path(ev.arena, io, base_dir, home_env, path_env, cmd_name, find_all, &matches);

        const entry = try value.new_table(&ev.o, ev.arena, 4, .object);
        try set_str(ev, entry, "name", cmd_name);
        const found = matches.items.len > 0;
        try value.raw_set_str(&ev.o, ev.arena, entry, "found", value.bool_value(found));
        const p_arr = try value.new_table(&ev.o, ev.arena, matches.items.len, .array);
        for (matches.items, 0..) |m, j| {
            try push_str(ev, p_arr, j + 1, m);
            all_paths_len += 1;
            try push_str(ev, all_paths_tbl, all_paths_len, m);
            try lines.append(ev.arena, m);
        }
        try value.raw_set_str(&ev.o, ev.arena, entry, "paths", value.table_value(p_arr));
        if (found) {
            try set_str(ev, entry, "path", matches.items[0]);
            if (first_found == null) first_found = matches.items[0];
        } else {
            all_found = false;
            try missing.append(ev.arena, cmd_name);
            try lines.append(ev.arena, try ev.arena.print("{s}: not found", .{cmd_name}));
        }
        try value.raw_set(
            &ev.o,
            ev.arena,
            entries_tbl,
            value.int_value(@intCast(i + 1)),
            value.table_value(entry),
        );
    }

    const text = try std.mem.join(ev.arena, "\n", lines.items);
    if (raw.expect == .fail and all_found) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "which: expected failure (expect=\"fail\"), but found: {s}",
                .{text},
            ),
        );
    }

    const out = try value.new_table(&ev.o, ev.arena, 9, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(all_found));
    try value.raw_set_str(&ev.o, ev.arena, out, "found", value.bool_value(all_found));
    try set_str(ev, out, "op", "which");
    if (first_found) |p| try set_str(ev, out, "path", p);
    try value.raw_set_str(&ev.o, ev.arena, out, "paths", value.table_value(all_paths_tbl));
    try value.raw_set_str(&ev.o, ev.arena, out, "entries", value.table_value(entries_tbl));
    try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(@intCast(all_paths_len)));
    if (!all_found) {
        const joined_missing = try std.mem.join(ev.arena, ", ", missing.items);
        try set_str(ev, out, "error", try ev.arena.print("not found: {s}", .{joined_missing}));
    }
    try set_str(ev, out, "text", text);
    return lib.ret1(ev, helpers.text_result(ev, out));
}

fn is_executable_file(io: std.Io, path: []const u8) bool {
    const st = fs_ops.stat_follow_opt(io, path) catch return false;
    const info = st orelse return false;
    if (info.kind != .file) return false;
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        return (info.permissions.toMode() & 0o111) != 0;
    }
    return true;
}

fn find_on_path(
    arena: Allocator,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    path_env: []const u8,
    cmd_name: []const u8,
    find_all: bool,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    if (std.mem.findAny(u8, cmd_name, "/\\") != null) {
        const cand = if (base_dir.len > 0)
            try platform_paths.tool_path(arena, base_dir, home_env, cmd_name)
        else
            cmd_name;
        if (is_executable_file(io, cand)) {
            try out.append(arena, cand);
        }
        return;
    }
    const win_exts = [_][]const u8{ "", ".exe", ".cmd", ".bat", ".com" };
    var it = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
    while (it.next()) |dir_entry| {
        const dir = if (dir_entry.len == 0) "." else dir_entry;
        if (comptime os_tag == .windows) {
            const has_ext = std.fs.path.extension(cmd_name).len > 0;
            for (win_exts) |ext| {
                if (has_ext and ext.len > 0) continue;
                const leaf = if (ext.len == 0)
                    cmd_name
                else
                    try std.fmt.allocPrint(arena, "{s}{s}", .{ cmd_name, ext });
                const cand = try std.fs.path.join(arena, &.{ dir, leaf });
                if (is_executable_file(io, cand)) {
                    try out.append(arena, cand);
                    if (!find_all) return;
                    break;
                }
            }
        } else {
            const cand = try std.fs.path.join(arena, &.{ dir, cmd_name });
            if (is_executable_file(io, cand)) {
                try out.append(arena, cand);
                if (!find_all) return;
            }
        }
    }
}

// ============================================================================
// 2. du{}
// ============================================================================

const DuRow = struct {
    path: []const u8,
    bytes: u64,
    files: u64,
    dirs: u64,
    depth: usize,
    is_dir: bool,
};

fn exec_du(
    ev: *Eval,
    io: std.Io,
    root: []const u8,
    home_env: []const u8,
    raw: RawCall,
) LuaFailure![]const Value {
    var max_depth: usize = if (raw.opt_summarize) 0 else (raw.opt_depth orelse DEPTH_MAX);
    var summarize = raw.opt_summarize;
    var include_files = raw.opt_all;
    var human = raw.opt_human;
    var operands: std.ArrayList([]const u8) = .empty;
    for (raw.named_paths) |p| try operands.append(ev.arena, p);
    var excludes: std.ArrayList([]const u8) = .empty;
    for (raw.opt_excludes) |pat| try excludes.append(ev.arena, pat);

    var i: usize = 0;
    var stop_flags = false;
    while (i < raw.argv.len) : (i += 1) {
        const tok = raw.argv[i];
        if (!stop_flags and std.mem.eql(u8, tok, "--")) {
            stop_flags = true;
            continue;
        }
        if (!stop_flags and tok.len >= 2 and tok[0] == '-') {
            if (std.mem.eql(u8, tok, "--summarize")) {
                summarize = true;
                max_depth = 0;
                continue;
            }
            if (std.mem.eql(u8, tok, "--all")) {
                include_files = true;
                continue;
            }
            if (std.mem.eql(u8, tok, "--human-readable")) {
                human = true;
                continue;
            }
            if (std.mem.eql(u8, tok, "--bytes")) continue;
            if (std.mem.startsWith(u8, tok, "--exclude=")) {
                try excludes.append(ev.arena, tok["--exclude=".len..]);
                continue;
            }
            if (std.mem.eql(u8, tok, "--exclude")) {
                i += 1;
                if (i >= raw.argv.len) return eval.throw(ev, "du: --exclude requires a pattern");
                try excludes.append(ev.arena, raw.argv[i]);
                continue;
            }
            if (std.mem.startsWith(u8, tok, "--max-depth=")) {
                const num_str = tok["--max-depth=".len..];
                max_depth = std.fmt.parseInt(usize, num_str, 10) catch {
                    return eval.throw(
                        ev,
                        try ev.arena.print("du: invalid max-depth '{s}'", .{num_str}),
                    );
                };
                continue;
            }
            if (std.mem.eql(u8, tok, "--max-depth")) {
                i += 1;
                if (i >= raw.argv.len) return eval.throw(ev, "du: --max-depth requires an integer");
                max_depth = std.fmt.parseInt(usize, raw.argv[i], 10) catch {
                    return eval.throw(
                        ev,
                        try ev.arena.print("du: invalid max-depth '{s}'", .{raw.argv[i]}),
                    );
                };
                continue;
            }
            if (tok[1] != '-') {
                var j: usize = 1;
                while (j < tok.len) : (j += 1) {
                    switch (tok[j]) {
                        's' => {
                            summarize = true;
                            max_depth = 0;
                        },
                        'a' => include_files = true,
                        'h' => human = true,
                        'b' => {},
                        'd' => {
                            const rest = tok[j + 1 ..];
                            const num_str = if (rest.len > 0) rest else blk: {
                                i += 1;
                                if (i >= raw.argv.len) {
                                    return eval.throw(ev, "du: -d requires a depth integer");
                                }
                                break :blk raw.argv[i];
                            };
                            max_depth = std.fmt.parseInt(usize, num_str, 10) catch {
                                return eval.throw(
                                    ev,
                                    try ev.arena.print("du: invalid depth '{s}'", .{num_str}),
                                );
                            };
                            break;
                        },
                        else => return eval.throw(ev, try ev.arena.print(
                            "du: unsupported flag '-{c}' " ++
                                "(supported: -s/--summarize, -d/--max-depth N, -a/--all, " ++
                                "-h/--human-readable, -b/--bytes, --exclude PAT)",
                            .{tok[j]},
                        )),
                    }
                }
                continue;
            }
            return eval.throw(ev, try ev.arena.print(
                "du: unsupported flag '{s}' " ++
                    "(supported: -s/--summarize, -d/--max-depth N, -a/--all, " ++
                    "-h/--human-readable, -b/--bytes, --exclude PAT)",
                .{tok},
            ));
        }
        if (raw.named_paths.len > 0) {
            return eval.throw(ev, "du: do not mix path/paths with positional paths");
        }
        try operands.append(ev.arena, tok);
    }

    if (operands.items.len == 0) {
        try operands.append(ev.arena, ".");
    }
    const base_dir = try fs_ops.resolve_base_dir(ev, root, home_env, raw.dir);

    var rows: std.ArrayList(DuRow) = .empty;
    var grand_total: u64 = 0;
    var visited: usize = 0;
    var truncated = false;

    const DirNode = struct {
        display: []const u8,
        resolved: []const u8,
        parent: ?usize,
        depth: usize,
        bytes: u64 = 0,
        files: u64 = 0,
        dirs: u64 = 0,
    };

    const cwd = std.Io.Dir.cwd();
    for (operands.items) |op_raw| {
        const resolved = try fs_ops.resolve_and_guard(ev, io, base_dir, home_env, op_raw, .read);
        const st = (fs_ops.lstat_opt(io, resolved) catch |err| {
            return finish_err(
                ev,
                .du,
                raw.expect,
                try ev.arena.print("du: cannot stat '{s}': {s}", .{ op_raw, @errorName(err) }),
            );
        }) orelse {
            return finish_err(
                ev,
                .du,
                raw.expect,
                try ev.arena.print(
                    "du: cannot access '{s}': no such file or directory",
                    .{op_raw},
                ),
            );
        };
        if (st.kind != .directory) {
            grand_total += st.size;
            try rows.append(ev.arena, .{
                .path = op_raw,
                .bytes = st.size,
                .files = 1,
                .dirs = 0,
                .depth = 0,
                .is_dir = false,
            });
            continue;
        }

        var nodes: std.ArrayList(DirNode) = .empty;
        try nodes.append(ev.arena, .{
            .display = op_raw,
            .resolved = resolved,
            .parent = null,
            .depth = 0,
        });
        var queue_head: usize = 0;
        while (queue_head < nodes.items.len) : (queue_head += 1) {
            const cur_idx = queue_head;
            const cur_resolved = nodes.items[cur_idx].resolved;
            const cur_display = nodes.items[cur_idx].display;
            const cur_depth = nodes.items[cur_idx].depth;
            if (cur_depth >= DEPTH_MAX) continue;

            var dir = cwd.openDir(io, cur_resolved, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            while (true) {
                const entry = (it.next(io) catch break) orelse break;
                visited += 1;
                if (visited > DU_ENTRIES_MAX) {
                    truncated = true;
                    break;
                }
                const child_resolved = try std.fs.path.join(
                    ev.arena,
                    &.{ cur_resolved, entry.name },
                );
                const child_display = if (std.mem.eql(u8, cur_display, "."))
                    try ev.arena.dupe(u8, entry.name)
                else
                    try std.fs.path.join(ev.arena, &.{ cur_display, entry.name });

                if (excludes.items.len > 0 and
                    matches_du_exclude(excludes.items, entry.name, child_display))
                {
                    continue;
                }
                if (entry.kind == .directory) {
                    nodes.items[cur_idx].dirs += 1;
                    try nodes.append(ev.arena, .{
                        .display = child_display,
                        .resolved = child_resolved,
                        .parent = cur_idx,
                        .depth = cur_depth + 1,
                    });
                } else {
                    const cst = fs_ops.lstat_opt(io, child_resolved) catch null;
                    const sz: u64 = if (cst) |info| info.size else 0;
                    nodes.items[cur_idx].bytes += sz;
                    nodes.items[cur_idx].files += 1;
                    if (include_files and !summarize and cur_depth + 1 <= max_depth) {
                        try rows.append(ev.arena, .{
                            .path = child_display,
                            .bytes = sz,
                            .files = 1,
                            .dirs = 0,
                            .depth = cur_depth + 1,
                            .is_dir = false,
                        });
                    }
                }
            }
            if (truncated) break;
        }

        // Bottom-up roll-up so each directory holds its full subtree totals.
        var idx = nodes.items.len;
        while (idx > 0) {
            idx -= 1;
            if (nodes.items[idx].parent) |p| {
                nodes.items[p].bytes += nodes.items[idx].bytes;
                nodes.items[p].files += nodes.items[idx].files;
                nodes.items[p].dirs += nodes.items[idx].dirs;
            }
        }
        grand_total += nodes.items[0].bytes;
        for (nodes.items) |n| {
            if (n.depth <= max_depth) {
                try rows.append(ev.arena, .{
                    .path = n.display,
                    .bytes = n.bytes,
                    .files = n.files,
                    .dirs = n.dirs,
                    .depth = n.depth,
                    .is_dir = true,
                });
            }
        }
    }

    // Sort descending by bytes for immediate hotspot visibility.
    std.mem.sort(DuRow, rows.items, {}, struct {
        fn less(_: void, a: DuRow, b: DuRow) bool {
            if (a.bytes != b.bytes) return a.bytes > b.bytes;
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);

    const entries_tbl = try value.new_table(&ev.o, ev.arena, rows.items.len, .array);
    var lines: std.ArrayList([]const u8) = .empty;
    for (rows.items, 0..) |r, idx| {
        const h = try format_human_bytes(ev.arena, r.bytes);
        const row_tbl = try value.new_table(&ev.o, ev.arena, 8, .object);
        try set_str(ev, row_tbl, "path", r.path);
        try value.raw_set_str(
            &ev.o,
            ev.arena,
            row_tbl,
            "bytes",
            value.int_value(@intCast(r.bytes)),
        );
        try value.raw_set_str(
            &ev.o,
            ev.arena,
            row_tbl,
            "files",
            value.int_value(@intCast(r.files)),
        );
        try value.raw_set_str(&ev.o, ev.arena, row_tbl, "dirs", value.int_value(@intCast(r.dirs)));
        try value.raw_set_str(
            &ev.o,
            ev.arena,
            row_tbl,
            "depth",
            value.int_value(@intCast(r.depth)),
        );
        try value.raw_set_str(&ev.o, ev.arena, row_tbl, "is_dir", value.bool_value(r.is_dir));
        try set_str(ev, row_tbl, "human", h);
        try value.raw_set(
            &ev.o,
            ev.arena,
            entries_tbl,
            value.int_value(@intCast(idx + 1)),
            value.table_value(row_tbl),
        );
        if (lines.items.len < TEXT_LINES_MAX) {
            if (human) {
                try lines.append(ev.arena, try ev.arena.print("{s}\t{s}", .{ h, r.path }));
            } else {
                try lines.append(ev.arena, try ev.arena.print("{d}\t{s}", .{ r.bytes, r.path }));
            }
        }
    }
    if (rows.items.len > TEXT_LINES_MAX) {
        try lines.append(
            ev.arena,
            try ev.arena.print("... ({d} more entries)", .{rows.items.len - TEXT_LINES_MAX}),
        );
    }
    if (truncated) {
        try lines.append(
            ev.arena,
            try ev.arena.print("du: truncated after {d} entries", .{DU_ENTRIES_MAX}),
        );
    }
    const text = try std.mem.join(ev.arena, "\n", lines.items);
    if (raw.expect == .fail) {
        return eval.throw(
            ev,
            "du: expected failure (expect=\"fail\"), but succeeded",
        );
    }

    const out = try value.new_table(&ev.o, ev.arena, 8, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(true));
    try set_str(ev, out, "op", "du");
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        out,
        "total_bytes",
        value.int_value(@intCast(grand_total)),
    );
    try set_str(ev, out, "human", try format_human_bytes(ev.arena, grand_total));
    try value.raw_set_str(&ev.o, ev.arena, out, "entries", value.table_value(entries_tbl));
    try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(@intCast(rows.items.len)));
    try value.raw_set_str(&ev.o, ev.arena, out, "truncated", value.bool_value(truncated));
    try set_str(ev, out, "text", text);
    return lib.ret1(ev, helpers.text_result(ev, out));
}

// ============================================================================
// 3. sha256{}
// ============================================================================

fn sha256_file_hex(io: std.Io, path: []const u8) !struct { hex: [64]u8, bytes: u64 } {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buf);
    var total: u64 = 0;
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return reader.err orelse error.ReadFailed,
        };
        hasher.update(chunk);
        total += chunk.len;
        reader.interface.toss(chunk.len);
    }
    const digest = hasher.finalResult();
    return .{ .hex = std.fmt.bytesToHex(digest, .lower), .bytes = total };
}

fn exec_sha256(
    ev: *Eval,
    io: std.Io,
    root: []const u8,
    home_env: []const u8,
    raw: RawCall,
) LuaFailure![]const Value {
    var check_mode = raw.opt_check;
    var operands: std.ArrayList([]const u8) = .empty;
    if (raw.opt_check_file) |cf| try operands.append(ev.arena, cf);
    for (raw.named_paths) |p| try operands.append(ev.arena, p);
    var pos_ops: usize = 0;
    var stop_flags = false;
    for (raw.argv) |tok| {
        if (!stop_flags and std.mem.eql(u8, tok, "--")) {
            stop_flags = true;
            continue;
        }
        if (!stop_flags and tok.len >= 2 and tok[0] == '-') {
            if (std.mem.eql(u8, tok, "-c") or std.mem.eql(u8, tok, "--check")) {
                check_mode = true;
                continue;
            }
            return eval.throw(
                ev,
                try ev.arena.print(
                    "sha256: unsupported flag '{s}' (supported: -c/--check)",
                    .{tok},
                ),
            );
        }
        pos_ops += 1;
        try operands.append(ev.arena, tok);
    }
    if (raw.has_named_operands and pos_ops > 0) {
        return eval.throw(
            ev,
            "sha256: do not mix named path/paths/check file with positional operands",
        );
    }

    if (raw.text_input) |text_data| {
        if (operands.items.len > 0) {
            return eval.throw(ev, "sha256: do not mix text=... with file operands");
        }
        if (check_mode) {
            const base_dir = try fs_ops.resolve_base_dir(ev, root, home_env, raw.dir);
            return exec_sha256_check_text(ev, io, base_dir, home_env, raw, text_data);
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text_data, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (raw.opt_expected_hash) |expected| {
            const matched = std.ascii.eqlIgnoreCase(&hex, expected);
            const entries_tbl = try value.new_table(&ev.o, ev.arena, 1, .array);
            const row = try value.new_table(&ev.o, ev.arena, 5, .object);
            try set_str(ev, row, "path", "<text>");
            try set_str(ev, row, "expected", expected);
            try set_str(ev, row, "hash", &hex);
            try value.raw_set_str(
                &ev.o,
                ev.arena,
                row,
                "bytes",
                value.int_value(@intCast(text_data.len)),
            );
            try value.raw_set_str(&ev.o, ev.arena, row, "ok", value.bool_value(matched));
            try value.raw_set(
                &ev.o,
                ev.arena,
                entries_tbl,
                value.int_value(1),
                value.table_value(row),
            );
            const line_txt = try ev.arena.print("<text>: {s}", .{if (matched) "OK" else "FAILED"});
            return finish_sha256_check(
                ev,
                raw,
                entries_tbl,
                &.{line_txt},
                1,
                if (matched) 0 else 1,
            );
        }
        if (raw.expect == .fail) {
            return eval.throw(ev, "sha256: expected failure (expect=\"fail\"), but succeeded");
        }
        const entries = try value.new_table(&ev.o, ev.arena, 1, .array);
        const row = try value.new_table(&ev.o, ev.arena, 3, .object);
        try set_str(ev, row, "path", "<text>");
        try set_str(ev, row, "hash", &hex);
        try value.raw_set_str(
            &ev.o,
            ev.arena,
            row,
            "bytes",
            value.int_value(@intCast(text_data.len)),
        );
        try value.raw_set(&ev.o, ev.arena, entries, value.int_value(1), value.table_value(row));

        const hashes = try value.new_table(&ev.o, ev.arena, 1, .object);
        try set_str(ev, hashes, "<text>", &hex);

        const out = try value.new_table(&ev.o, ev.arena, 8, .object);
        try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(true));
        try set_str(ev, out, "op", "sha256");
        try set_str(ev, out, "hash", &hex);
        try value.raw_set_str(&ev.o, ev.arena, out, "hashes", value.table_value(hashes));
        try value.raw_set_str(&ev.o, ev.arena, out, "entries", value.table_value(entries));
        try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(1));
        try set_str(ev, out, "text", &hex);
        return lib.ret1(ev, helpers.text_result(ev, out));
    }

    if (operands.items.len == 0) {
        return finish_err(
            ev,
            .sha256,
            raw.expect,
            try ev.arena.print("sha256: missing file operand (usage: {s})", .{Op.sha256.usage()}),
        );
    }

    const base_dir = try fs_ops.resolve_base_dir(ev, root, home_env, raw.dir);

    if (raw.opt_expected_hash) |expected| {
        const entries_tbl = try value.new_table(&ev.o, ev.arena, operands.items.len, .array);
        var lines: std.ArrayList([]const u8) = .empty;
        var failures: usize = 0;
        for (operands.items, 0..) |op_raw, idx| {
            const resolved = try fs_ops.resolve_and_guard(
                ev,
                io,
                base_dir,
                home_env,
                op_raw,
                .read,
            );
            const hashed_opt = sha256_file_hex(io, resolved) catch null;
            const matched = if (hashed_opt) |h|
                std.ascii.eqlIgnoreCase(&h.hex, expected)
            else
                false;
            if (!matched) failures += 1;
            const row = try value.new_table(&ev.o, ev.arena, 5, .object);
            try set_str(ev, row, "path", op_raw);
            try set_str(ev, row, "expected", expected);
            if (hashed_opt) |h| {
                try set_str(ev, row, "hash", &h.hex);
                try value.raw_set_str(
                    &ev.o,
                    ev.arena,
                    row,
                    "bytes",
                    value.int_value(@intCast(h.bytes)),
                );
            }
            try value.raw_set_str(&ev.o, ev.arena, row, "ok", value.bool_value(matched));
            try value.raw_set(
                &ev.o,
                ev.arena,
                entries_tbl,
                value.int_value(@intCast(idx + 1)),
                value.table_value(row),
            );
            try lines.append(
                ev.arena,
                try ev.arena.print("{s}: {s}", .{ op_raw, if (matched) "OK" else "FAILED" }),
            );
        }
        return finish_sha256_check(ev, raw, entries_tbl, lines.items, operands.items.len, failures);
    }

    if (check_mode) {
        return exec_sha256_check(ev, io, base_dir, home_env, raw, operands.items);
    }
    const entries_tbl = try value.new_table(&ev.o, ev.arena, operands.items.len, .array);
    const hashes_tbl = try value.new_table(&ev.o, ev.arena, operands.items.len, .object);
    var lines: std.ArrayList([]const u8) = .empty;
    var first_hash: ?[]const u8 = null;

    for (operands.items, 0..) |op_raw, idx| {
        const resolved = try fs_ops.resolve_and_guard(ev, io, base_dir, home_env, op_raw, .read);
        const st = (fs_ops.stat_follow_opt(io, resolved) catch |err| {
            return finish_err(
                ev,
                .sha256,
                raw.expect,
                try ev.arena.print("sha256: cannot stat '{s}': {s}", .{ op_raw, @errorName(err) }),
            );
        }) orelse {
            return finish_err(
                ev,
                .sha256,
                raw.expect,
                try ev.arena.print("sha256: cannot open '{s}': no such file", .{op_raw}),
            );
        };
        if (st.kind == .directory) {
            return finish_err(
                ev,
                .sha256,
                raw.expect,
                try ev.arena.print("sha256: '{s}' is a directory", .{op_raw}),
            );
        }
        const hashed = sha256_file_hex(io, resolved) catch |err| {
            return finish_err(
                ev,
                .sha256,
                raw.expect,
                try ev.arena.print(
                    "sha256: failed reading '{s}': {s}",
                    .{ op_raw, @errorName(err) },
                ),
            );
        };
        const hex_copy = try ev.arena.dupe(u8, &hashed.hex);
        if (first_hash == null) first_hash = hex_copy;
        try set_str(ev, hashes_tbl, op_raw, hex_copy);

        const row = try value.new_table(&ev.o, ev.arena, 4, .object);
        try set_str(ev, row, "path", op_raw);
        try set_str(ev, row, "hash", hex_copy);
        try value.raw_set_str(
            &ev.o,
            ev.arena,
            row,
            "bytes",
            value.int_value(@intCast(hashed.bytes)),
        );
        try value.raw_set(
            &ev.o,
            ev.arena,
            entries_tbl,
            value.int_value(@intCast(idx + 1)),
            value.table_value(row),
        );
        try lines.append(ev.arena, try ev.arena.print("{s}  {s}", .{ hex_copy, op_raw }));
    }

    const text = try std.mem.join(ev.arena, "\n", lines.items);
    if (raw.expect == .fail) {
        return eval.throw(
            ev,
            "sha256: expected failure (expect=\"fail\"), but succeeded",
        );
    }

    const out = try value.new_table(&ev.o, ev.arena, 8, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(true));
    try set_str(ev, out, "op", "sha256");
    if (first_hash) |h| try set_str(ev, out, "hash", h);
    try value.raw_set_str(&ev.o, ev.arena, out, "hashes", value.table_value(hashes_tbl));
    try value.raw_set_str(&ev.o, ev.arena, out, "entries", value.table_value(entries_tbl));
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        out,
        "count",
        value.int_value(@intCast(operands.items.len)),
    );
    try set_str(ev, out, "text", text);
    return lib.ret1(ev, helpers.text_result(ev, out));
}

fn check_manifest_lines(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    raw: RawCall,
    source_label: []const u8,
    content: []const u8,
    entries_tbl: TableId,
    lines: *std.ArrayList([]const u8),
    count: *usize,
    failures: *usize,
) LuaFailure!void {
    var line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const well_formed = line.len >= 66 and is_sha256_hex(line[0..64]) and
            (line[64] == ' ' or line[64] == '\t');
        if (!well_formed) {
            failures.* += 1;
            count.* += 1;
            const row = try value.new_table(&ev.o, ev.arena, 3, .object);
            try set_str(ev, row, "path", line);
            try value.raw_set_str(&ev.o, ev.arena, row, "ok", value.bool_value(false));
            try value.raw_set(
                &ev.o,
                ev.arena,
                entries_tbl,
                value.int_value(@intCast(count.*)),
                value.table_value(row),
            );
            try lines.append(
                ev.arena,
                try ev.arena.print(
                    "{s}: FAILED (malformed line in {s})",
                    .{ line, source_label },
                ),
            );
            continue;
        }
        const expected_hex = line[0..64];
        var path_start: usize = 64;
        while (path_start < line.len and
            (line[path_start] == ' ' or line[path_start] == '\t')) : (path_start += 1)
        {}
        if (path_start < line.len and line[path_start] == '*') path_start += 1;
        const target_path = line[path_start..];
        if (target_path.len == 0) {
            failures.* += 1;
            count.* += 1;
            const row = try value.new_table(&ev.o, ev.arena, 3, .object);
            try set_str(ev, row, "path", line);
            try value.raw_set_str(&ev.o, ev.arena, row, "ok", value.bool_value(false));
            try value.raw_set(
                &ev.o,
                ev.arena,
                entries_tbl,
                value.int_value(@intCast(count.*)),
                value.table_value(row),
            );
            try lines.append(
                ev.arena,
                try ev.arena.print(
                    "{s}: FAILED (missing path in {s})",
                    .{ line, source_label },
                ),
            );
            continue;
        }

        const target_resolved = try fs_ops.resolve_and_guard(
            ev,
            io,
            base_dir,
            home_env,
            target_path,
            .read,
        );
        const hashed_opt = sha256_file_hex(io, target_resolved) catch null;
        const matched = if (hashed_opt) |h|
            std.ascii.eqlIgnoreCase(&h.hex, expected_hex)
        else
            false;
        if (!matched) failures.* += 1;
        count.* += 1;

        const row = try value.new_table(&ev.o, ev.arena, 5, .object);
        try set_str(ev, row, "path", target_path);
        try set_str(ev, row, "expected", expected_hex);
        if (hashed_opt) |h| {
            try set_str(ev, row, "hash", &h.hex);
            try value.raw_set_str(
                &ev.o,
                ev.arena,
                row,
                "bytes",
                value.int_value(@intCast(h.bytes)),
            );
        }
        try value.raw_set_str(&ev.o, ev.arena, row, "ok", value.bool_value(matched));
        try value.raw_set(
            &ev.o,
            ev.arena,
            entries_tbl,
            value.int_value(@intCast(count.*)),
            value.table_value(row),
        );
        try lines.append(
            ev.arena,
            try ev.arena.print("{s}: {s}", .{ target_path, if (matched) "OK" else "FAILED" }),
        );
        _ = raw;
    }
}

fn finish_sha256_check(
    ev: *Eval,
    raw: RawCall,
    entries_tbl: TableId,
    lines: []const []const u8,
    count: usize,
    failures: usize,
) LuaFailure![]const Value {
    const ok = failures == 0;
    const text = try std.mem.join(ev.arena, "\n", lines);
    if (ok and raw.expect == .fail) {
        return eval.throw(
            ev,
            "sha256: expected failure (expect=\"fail\"), but all checksums matched",
        );
    }

    const out = try value.new_table(&ev.o, ev.arena, 9, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(ok));
    try set_str(ev, out, "op", "sha256");
    try set_str(ev, out, "mode", "check");
    try value.raw_set_str(&ev.o, ev.arena, out, "entries", value.table_value(entries_tbl));
    try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(@intCast(count)));
    try value.raw_set_str(&ev.o, ev.arena, out, "failed", value.int_value(@intCast(failures)));
    if (!ok) {
        try set_str(
            ev,
            out,
            "error",
            try ev.arena.print("{d} of {d} checksums FAILED", .{ failures, count }),
        );
    }
    try set_str(ev, out, "text", text);
    return lib.ret1(ev, helpers.text_result(ev, out));
}

fn exec_sha256_check_text(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    raw: RawCall,
    content: []const u8,
) LuaFailure![]const Value {
    const entries_tbl = try value.new_table(&ev.o, ev.arena, 8, .array);
    var lines: std.ArrayList([]const u8) = .empty;
    var count: usize = 0;
    var failures: usize = 0;
    try check_manifest_lines(
        ev,
        io,
        base_dir,
        home_env,
        raw,
        "<text>",
        content,
        entries_tbl,
        &lines,
        &count,
        &failures,
    );
    return finish_sha256_check(ev, raw, entries_tbl, lines.items, count, failures);
}

fn exec_sha256_check(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    raw: RawCall,
    sum_files: []const []const u8,
) LuaFailure![]const Value {
    const entries_tbl = try value.new_table(&ev.o, ev.arena, 8, .array);
    var lines: std.ArrayList([]const u8) = .empty;
    var count: usize = 0;
    var failures: usize = 0;

    for (sum_files) |sf| {
        const resolved = try fs_ops.resolve_and_guard(ev, io, base_dir, home_env, sf, .read);
        const content = std.Io.Dir.cwd().readFileAlloc(
            io,
            resolved,
            ev.arena,
            .limited(2 * 1024 * 1024),
        ) catch |err| {
            return finish_err(
                ev,
                .sha256,
                raw.expect,
                try ev.arena.print("sha256: cannot read '{s}': {s}", .{ sf, @errorName(err) }),
            );
        };
        try check_manifest_lines(
            ev,
            io,
            base_dir,
            home_env,
            raw,
            sf,
            content,
            entries_tbl,
            &lines,
            &count,
            &failures,
        );
    }

    return finish_sha256_check(ev, raw, entries_tbl, lines.items, count, failures);
}

// ============================================================================
// 4. diff{}
// ============================================================================

fn is_binary_sample(bytes: []const u8) bool {
    const sample = bytes[0..@min(bytes.len, 8192)];
    return std.mem.findScalar(u8, sample, 0) != null;
}

fn normalize_for_diff(
    arena: Allocator,
    bytes: []const u8,
    ignore_all_space: bool,
    ignore_space_change: bool,
    ignore_case: bool,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, bytes.len);
    var line_it = std.mem.splitScalar(u8, bytes, '\n');
    var first_line = true;
    while (line_it.next()) |raw_line| {
        if (!first_line) try out.append(arena, '\n');
        first_line = false;
        const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
            raw_line[0 .. raw_line.len - 1]
        else
            raw_line;
        if (ignore_all_space) {
            for (line) |ch| {
                if (ch == ' ' or ch == '\t' or ch == '\r') continue;
                try out.append(arena, if (ignore_case) std.ascii.toLower(ch) else ch);
            }
        } else if (ignore_space_change) {
            const trimmed = std.mem.trimEnd(u8, line, " \t");
            var in_ws = false;
            for (trimmed) |ch| {
                if (ch == ' ' or ch == '\t') {
                    if (!in_ws) {
                        try out.append(arena, ' ');
                        in_ws = true;
                    }
                    continue;
                }
                in_ws = false;
                try out.append(arena, if (ignore_case) std.ascii.toLower(ch) else ch);
            }
        } else {
            for (line) |ch| {
                try out.append(arena, if (ignore_case) std.ascii.toLower(ch) else ch);
            }
        }
    }
    return out.items;
}

fn exec_diff(
    ev: *Eval,
    io: std.Io,
    root: []const u8,
    home_env: []const u8,
    raw: RawCall,
) LuaFailure![]const Value {
    var brief = raw.opt_brief;
    var context: u32 = raw.opt_context orelse line_diff.CONTEXT;
    var ignore_all_space = raw.opt_ignore_all_space;
    var ignore_space_change = raw.opt_ignore_space_change;
    var ignore_case = raw.opt_ignore_case;
    var operands: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var stop_flags = false;
    while (i < raw.argv.len) : (i += 1) {
        const tok = raw.argv[i];
        if (!stop_flags and std.mem.eql(u8, tok, "--")) {
            stop_flags = true;
            continue;
        }
        if (!stop_flags and tok.len >= 2 and tok[0] == '-') {
            if (std.mem.eql(u8, tok, "-u")) continue;
            if (std.mem.eql(u8, tok, "--unified")) {
                if (i + 1 < raw.argv.len) {
                    const has_named_sides = raw.opt_a != null or raw.opt_a_text != null or
                        raw.opt_b != null or raw.opt_b_text != null or raw.text_input != null;
                    if (has_named_sides or (raw.argv.len - (i + 2)) >= 2) {
                        if (std.fmt.parseInt(u32, raw.argv[i + 1], 10)) |n| {
                            context = n;
                            i += 1;
                        } else |_| {}
                    }
                }
                continue;
            }
            if (std.mem.startsWith(u8, tok, "--unified=")) {
                const n_str = tok["--unified=".len..];
                context = std.fmt.parseInt(u32, n_str, 10) catch {
                    return eval.throw(
                        ev,
                        try ev.arena.print("diff: invalid --unified value '{s}'", .{n_str}),
                    );
                };
                continue;
            }
            if (std.mem.eql(u8, tok, "--brief") or std.mem.eql(u8, tok, "-q")) {
                brief = true;
                continue;
            }
            if (std.mem.eql(u8, tok, "--ignore-all-space")) {
                ignore_all_space = true;
                continue;
            }
            if (std.mem.eql(u8, tok, "--ignore-space-change")) {
                ignore_space_change = true;
                continue;
            }
            if (std.mem.eql(u8, tok, "--ignore-case")) {
                ignore_case = true;
                continue;
            }
            if (tok[1] != '-') {
                var j: usize = 1;
                while (j < tok.len) : (j += 1) {
                    switch (tok[j]) {
                        'u' => {},
                        'q' => brief = true,
                        'w' => ignore_all_space = true,
                        'b' => ignore_space_change = true,
                        'i' => ignore_case = true,
                        'U' => {
                            const rest = tok[j + 1 ..];
                            const num_str = if (rest.len > 0) rest else blk: {
                                i += 1;
                                if (i >= raw.argv.len) {
                                    return eval.throw(ev, "diff: -U requires a context line count");
                                }
                                break :blk raw.argv[i];
                            };
                            context = std.fmt.parseInt(u32, num_str, 10) catch {
                                return eval.throw(
                                    ev,
                                    try ev.arena.print("diff: invalid -U value '{s}'", .{num_str}),
                                );
                            };
                            break;
                        },
                        else => return eval.throw(ev, try ev.arena.print(
                            "diff: unsupported flag '-{c}' " ++
                                "(supported: -u/--unified, -q/--brief, -U N, -w, -b, -i)",
                            .{tok[j]},
                        )),
                    }
                }
                continue;
            }
            return eval.throw(ev, try ev.arena.print(
                "diff: unsupported flag '{s}' " ++
                    "(supported: -u/--unified, -q/--brief, -U N, -w, -b, -i)",
                .{tok},
            ));
        }
        try operands.append(ev.arena, tok);
    }

    var a_label: []const u8 = "a";
    var b_label: []const u8 = "b";
    var a_bytes: []const u8 = "";
    var b_bytes: []const u8 = "";
    const cwd = std.Io.Dir.cwd();
    var base_dir_opt: ?[]const u8 = null;

    var op_idx: usize = 0;
    if (raw.opt_a_text) |txt| {
        a_bytes = txt;
        a_label = "a";
    } else {
        const a_path = raw.opt_a orelse blk: {
            if (op_idx >= operands.items.len) {
                return finish_err(ev, .diff, raw.expect, try ev.arena.print(
                    "diff: expects 2 inputs (files or a_text/b_text; usage: {s})",
                    .{Op.diff.usage()},
                ));
            }
            const p = operands.items[op_idx];
            op_idx += 1;
            break :blk p;
        };
        const bd = base_dir_opt orelse blk: {
            const resolved_bd = try fs_ops.resolve_base_dir(ev, root, home_env, raw.dir);
            base_dir_opt = resolved_bd;
            break :blk resolved_bd;
        };
        const a_res = try fs_ops.resolve_and_guard(ev, io, bd, home_env, a_path, .read);
        a_bytes = cwd.readFileAlloc(io, a_res, ev.arena, .limited(DIFF_FILE_MAX)) catch |err| {
            return finish_err(
                ev,
                .diff,
                raw.expect,
                try ev.arena.print("diff: cannot read '{s}': {s}", .{ a_path, @errorName(err) }),
            );
        };
        a_label = a_path;
    }

    if (raw.opt_b_text orelse raw.text_input) |txt| {
        b_bytes = txt;
        b_label = if (raw.opt_b_text != null) "b" else "<text>";
    } else {
        const b_path = raw.opt_b orelse blk: {
            if (op_idx >= operands.items.len) {
                return finish_err(ev, .diff, raw.expect, try ev.arena.print(
                    "diff: expects 2 inputs (files or a_text/b_text; usage: {s})",
                    .{Op.diff.usage()},
                ));
            }
            const p = operands.items[op_idx];
            op_idx += 1;
            break :blk p;
        };
        const bd = base_dir_opt orelse blk: {
            const resolved_bd = try fs_ops.resolve_base_dir(ev, root, home_env, raw.dir);
            base_dir_opt = resolved_bd;
            break :blk resolved_bd;
        };
        const b_res = try fs_ops.resolve_and_guard(ev, io, bd, home_env, b_path, .read);
        b_bytes = cwd.readFileAlloc(io, b_res, ev.arena, .limited(DIFF_FILE_MAX)) catch |err| {
            return finish_err(
                ev,
                .diff,
                raw.expect,
                try ev.arena.print("diff: cannot read '{s}': {s}", .{ b_path, @errorName(err) }),
            );
        };
        b_label = b_path;
    }

    if (op_idx < operands.items.len) {
        return finish_err(ev, .diff, raw.expect, try ev.arena.print(
            "diff: unexpected extra operand '{s}' (expects exactly 2 inputs)",
            .{operands.items[op_idx]},
        ));
    }

    const binary = is_binary_sample(a_bytes) or is_binary_sample(b_bytes);
    const has_norm = !binary and (ignore_all_space or ignore_space_change or ignore_case);
    const a_cmp = if (has_norm)
        try normalize_for_diff(
            ev.arena,
            a_bytes,
            ignore_all_space,
            ignore_space_change,
            ignore_case,
        )
    else
        a_bytes;
    const b_cmp = if (has_norm)
        try normalize_for_diff(
            ev.arena,
            b_bytes,
            ignore_all_space,
            ignore_space_change,
            ignore_case,
        )
    else
        b_bytes;

    const equal = std.mem.eql(u8, a_cmp, b_cmp);
    var added: usize = 0;
    var removed: usize = 0;
    var patch_text: []const u8 = "";

    if (!equal) {
        if (binary) {
            patch_text = try ev.arena.print(
                "Binary files {s} and {s} differ",
                .{ a_label, b_label },
            );
        } else if (brief) {
            patch_text = try ev.arena.print("Files {s} and {s} differ", .{ a_label, b_label });
        } else {
            const made = try line_diff.patch_with_compare(
                ev.arena,
                a_bytes,
                b_bytes,
                a_cmp,
                b_cmp,
                context,
            );
            if (made) |p| {
                added = p.added;
                removed = p.removed;
                if (p.text.len == 0) {
                    patch_text = try ev.arena.print(
                        "--- {s}\n+++ {s}\n\\ No newline at end of file difference",
                        .{ a_label, b_label },
                    );
                } else {
                    patch_text = try ev.arena.print(
                        "--- {s}\n+++ {s}\n{s}",
                        .{ a_label, b_label, p.text },
                    );
                }
            } else {
                patch_text = try ev.arena.print(
                    "Files {s} and {s} differ (exceeds {d} lines)",
                    .{ a_label, b_label, line_diff.LINES_MAX },
                );
            }
        }
    }
    if (raw.expect == .fail and equal) {
        return eval.throw(
            ev,
            "diff: expected failure/difference (expect=\"fail\"), but inputs are identical",
        );
    }

    const out = try value.new_table(&ev.o, ev.arena, 9, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(true));
    try set_str(ev, out, "op", "diff");
    try value.raw_set_str(&ev.o, ev.arena, out, "changed", value.bool_value(!equal));
    try value.raw_set_str(&ev.o, ev.arena, out, "equal", value.bool_value(equal));
    try value.raw_set_str(&ev.o, ev.arena, out, "binary", value.bool_value(binary));
    try value.raw_set_str(&ev.o, ev.arena, out, "added", value.int_value(@intCast(added)));
    try value.raw_set_str(&ev.o, ev.arena, out, "removed", value.int_value(@intCast(removed)));
    try set_str(ev, out, "patch", patch_text);
    try set_str(ev, out, "text", patch_text);
    return lib.ret1(ev, helpers.text_result(ev, out));
}

// ============================================================================
// Archive path sanitization (shared by tar{} and unzip{})
// ============================================================================

/// Sanitizes an archive entry path against zip-slip / traversal / absolute / Windows drive paths,
/// optionally stripping leading path components. Returns `null` when skipped by `strip_components`.
pub fn sanitize_archive_rel_path(
    arena: Allocator,
    raw_name: []const u8,
    strip_components: u32,
) error{ OutOfMemory, UnsafeArchivePath }!?[]const u8 {
    if (raw_name.len == 0) return error.UnsafeArchivePath;
    if (std.mem.findScalar(u8, raw_name, 0) != null) return error.UnsafeArchivePath;
    if (raw_name[0] == '/' or raw_name[0] == '\\') return error.UnsafeArchivePath;
    if (raw_name.len >= 2 and std.ascii.isAlphabetic(raw_name[0]) and raw_name[1] == ':') {
        return error.UnsafeArchivePath;
    }

    var parts: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start <= raw_name.len) {
        const end = std.mem.findAnyPos(u8, raw_name, start, "/\\") orelse raw_name.len;
        const seg = raw_name[start..end];
        if (seg.len > 0) {
            if (std.mem.eql(u8, seg, "..")) return error.UnsafeArchivePath;
            if (!std.mem.eql(u8, seg, ".")) {
                try parts.append(arena, seg);
            }
        }
        if (end == raw_name.len) break;
        start = end + 1;
    }

    if (parts.items.len <= strip_components) return null;
    const kept = parts.items[strip_components..];
    return try std.mem.join(arena, "/", kept);
}

// ============================================================================
// 5. tar{}
// ============================================================================

const TarMode = enum { none, list, extract, create };

/// Verifies and (when `!dry`) creates every parent directory component of `safe_rel` under
/// `real_dest`, refusing any intermediate symlink component on disk so chained or pre-existing
/// symlinks can never redirect writes outside `real_dest`.
fn prepare_extract_target(
    ev: *Eval,
    io: std.Io,
    op: Op,
    real_dest: []const u8,
    safe_rel: []const u8,
    is_dir: bool,
    dry: bool,
) LuaFailure!struct { parent: []const u8, out_path: []const u8 } {
    const lexical_out = try std.fs.path.join(ev.arena, &.{ real_dest, safe_rel });
    if (!fs_ops.is_ancestor_path(real_dest, lexical_out)) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "{s}: blocked path escaping destination '{s}'",
                .{ op.name(), safe_rel },
            ),
        );
    }
    try fs_ops.guard_path(ev, lexical_out, .write);

    const cwd = std.Io.Dir.cwd();
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, safe_rel, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        try parts.append(ev.arena, comp);
    }
    if (parts.items.len == 0) {
        return eval.throw(ev, try ev.arena.print("{s}: empty archive path", .{op.name()}));
    }

    const dir_count: usize = if (is_dir) parts.items.len else parts.items.len - 1;
    var cur = real_dest;
    for (parts.items[0..dir_count]) |comp| {
        const next = try std.fs.path.join(ev.arena, &.{ cur, comp });
        if (!fs_ops.is_ancestor_path(real_dest, next)) {
            return eval.throw(
                ev,
                try ev.arena.print(
                    "{s}: blocked path escaping destination '{s}'",
                    .{ op.name(), safe_rel },
                ),
            );
        }
        const st_opt = fs_ops.lstat_opt(io, next) catch null;
        if (st_opt) |st| {
            if (st.kind == .sym_link) {
                return eval.throw(ev, try ev.arena.print(
                    "{s}: blocked symlink directory component '{s}' in destination path '{s}'",
                    .{ op.name(), comp, safe_rel },
                ));
            }
            if (st.kind != .directory) {
                return eval.throw(ev, try ev.arena.print(
                    "{s}: destination component '{s}' in '{s}' is not a directory",
                    .{ op.name(), comp, safe_rel },
                ));
            }
        } else if (!dry) {
            try fs_ops.guard_path(ev, next, .write);
            cwd.createDir(io, next, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return eval.throw(ev, try ev.arena.print(
                    "{s}: mkdir failed for '{s}': {s}",
                    .{ op.name(), safe_rel, @errorName(err) },
                )),
            };
        }
        const real_next = if (!dry or st_opt != null)
            try fs_ops.canonical_target(ev.arena, io, next)
        else
            next;
        if (!fs_ops.is_ancestor_path(real_dest, real_next)) {
            return eval.throw(
                ev,
                try ev.arena.print(
                    "{s}: blocked path escaping destination '{s}'",
                    .{ op.name(), safe_rel },
                ),
            );
        }
        try fs_ops.guard_path(ev, real_next, .write);
        cur = real_next;
    }

    if (is_dir) {
        return .{ .parent = cur, .out_path = cur };
    }
    const leaf = parts.items[parts.items.len - 1];
    const real_out = try std.fs.path.join(ev.arena, &.{ cur, leaf });
    if (!fs_ops.is_ancestor_path(real_dest, real_out)) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "{s}: blocked path escaping destination '{s}'",
                .{ op.name(), safe_rel },
            ),
        );
    }
    try fs_ops.guard_path(ev, real_out, .write);
    return .{ .parent = cur, .out_path = real_out };
}

fn has_mid_path_parent_ref(link_name: []const u8) bool {
    var seen_segment = false;
    var it = std.mem.splitAny(u8, link_name, "/\\");
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (seen_segment) return true;
        } else {
            seen_segment = true;
        }
    }
    return false;
}

fn is_bsd_tar_flags(tok: []const u8) bool {
    if (tok.len == 0 or tok[0] == '-') return false;
    var has_mode = false;
    for (tok) |ch| {
        switch (ch) {
            't', 'x', 'c' => has_mode = true,
            'z', 'f', 'C', 'k', 'v' => {},
            else => return false,
        }
    }
    return has_mode;
}

fn set_tar_mode(ev: *Eval, mode: *TarMode, next: TarMode) LuaFailure!void {
    if (mode.* != .none and mode.* != next) {
        return eval.throw(
            ev,
            "tar: conflicting modes (specify only one of -t/list, -x/extract, or -c/create)",
        );
    }
    mode.* = next;
}

fn exec_tar(
    ev: *Eval,
    io: std.Io,
    root: []const u8,
    home_env: []const u8,
    raw: RawCall,
) LuaFailure![]const Value {
    var mode: TarMode = .none;
    if (raw.opt_list) try set_tar_mode(ev, &mode, .list);
    if (raw.opt_extract) try set_tar_mode(ev, &mode, .extract);
    if (raw.opt_create) try set_tar_mode(ev, &mode, .create);

    var gzip_flag = false;
    var keep_old = raw.opt_keep_old;
    var verbose = raw.opt_verbose;
    var strip_components: u32 = raw.opt_strip orelse 0;
    var archive_raw: ?[]const u8 = raw.opt_file;
    var change_dir: ?[]const u8 = raw.opt_dest;
    var operands: std.ArrayList([]const u8) = .empty;
    for (raw.named_paths) |p| try operands.append(ev.arena, p);
    var pos_ops: usize = 0;

    var i: usize = 0;
    var stop_flags = false;
    while (i < raw.argv.len) : (i += 1) {
        const tok = raw.argv[i];
        if (!stop_flags and std.mem.eql(u8, tok, "--")) {
            stop_flags = true;
            continue;
        }
        const bsd_first = !stop_flags and i == 0 and mode == .none and is_bsd_tar_flags(tok);
        if (bsd_first or (!stop_flags and tok.len >= 2 and tok[0] == '-')) {
            if (!bsd_first and tok[1] == '-') {
                if (std.mem.eql(u8, tok, "--list")) {
                    try set_tar_mode(ev, &mode, .list);
                } else if (std.mem.eql(u8, tok, "--extract") or std.mem.eql(u8, tok, "--get")) {
                    try set_tar_mode(ev, &mode, .extract);
                } else if (std.mem.eql(u8, tok, "--create")) {
                    try set_tar_mode(ev, &mode, .create);
                } else if (std.mem.eql(u8, tok, "--gzip") or std.mem.eql(u8, tok, "--gunzip")) {
                    gzip_flag = true;
                } else if (std.mem.eql(u8, tok, "--keep-old-files")) {
                    keep_old = true;
                } else if (std.mem.eql(u8, tok, "--verbose")) {
                    verbose = true;
                } else if (std.mem.startsWith(u8, tok, "--file=")) {
                    archive_raw = tok["--file=".len..];
                } else if (std.mem.eql(u8, tok, "--file")) {
                    i += 1;
                    if (i >= raw.argv.len) {
                        return eval.throw(ev, "tar: --file requires an archive path");
                    }
                    archive_raw = raw.argv[i];
                } else if (std.mem.startsWith(u8, tok, "--directory=")) {
                    change_dir = tok["--directory=".len..];
                } else if (std.mem.eql(u8, tok, "--directory")) {
                    i += 1;
                    if (i >= raw.argv.len) {
                        return eval.throw(ev, "tar: --directory requires a directory path");
                    }
                    change_dir = raw.argv[i];
                } else if (std.mem.startsWith(u8, tok, "--strip-components=")) {
                    const n_str = tok["--strip-components=".len..];
                    strip_components = std.fmt.parseInt(u32, n_str, 10) catch {
                        return eval.throw(
                            ev,
                            try ev.arena.print("tar: invalid --strip-components '{s}'", .{n_str}),
                        );
                    };
                } else if (std.mem.eql(u8, tok, "--strip-components")) {
                    i += 1;
                    if (i >= raw.argv.len) {
                        return eval.throw(ev, "tar: --strip-components requires an integer");
                    }
                    strip_components = std.fmt.parseInt(u32, raw.argv[i], 10) catch {
                        return eval.throw(
                            ev,
                            try ev.arena.print(
                                "tar: invalid --strip-components '{s}'",
                                .{raw.argv[i]},
                            ),
                        );
                    };
                } else {
                    return eval.throw(ev, try ev.arena.print(
                        "tar: unsupported flag '{s}' " ++
                            "(supported: -t/-x/-c, -z, -f, -C, -k, -v, --strip-components)",
                        .{tok},
                    ));
                }
                continue;
            }
            var j: usize = if (bsd_first) 0 else 1;
            while (j < tok.len) : (j += 1) {
                switch (tok[j]) {
                    't' => try set_tar_mode(ev, &mode, .list),
                    'x' => try set_tar_mode(ev, &mode, .extract),
                    'c' => try set_tar_mode(ev, &mode, .create),
                    'z' => gzip_flag = true,
                    'k' => keep_old = true,
                    'v' => verbose = true,
                    'f' => {
                        if (bsd_first) {
                            if (i + 1 < raw.argv.len) {
                                i += 1;
                                archive_raw = raw.argv[i];
                            } else if (archive_raw == null) {
                                return eval.throw(ev, "tar: -f requires an archive path");
                            }
                            continue;
                        }
                        const rest = tok[j + 1 ..];
                        if (rest.len > 0) {
                            archive_raw = rest;
                        } else if (i + 1 < raw.argv.len) {
                            i += 1;
                            archive_raw = raw.argv[i];
                        } else if (archive_raw == null) {
                            return eval.throw(ev, "tar: -f requires an archive path");
                        }
                        break;
                    },
                    'C' => {
                        if (bsd_first) {
                            if (i + 1 < raw.argv.len) {
                                i += 1;
                                change_dir = raw.argv[i];
                            } else if (change_dir == null) {
                                return eval.throw(ev, "tar: -C requires a directory path");
                            }
                            continue;
                        }
                        const rest = tok[j + 1 ..];
                        if (rest.len > 0) {
                            change_dir = rest;
                        } else if (i + 1 < raw.argv.len) {
                            i += 1;
                            change_dir = raw.argv[i];
                        } else if (change_dir == null) {
                            return eval.throw(ev, "tar: -C requires a directory path");
                        }
                        break;
                    },
                    else => return eval.throw(ev, try ev.arena.print(
                        "tar: unsupported flag '-{c}' (supported: -t, -x, -c, -z, -f, -C, -k, -v)",
                        .{tok[j]},
                    )),
                }
            }
            continue;
        }
        pos_ops += 1;
        try operands.append(ev.arena, tok);
    }
    if (raw.named_paths.len > 0 and pos_ops > 0) {
        return eval.throw(ev, "tar: do not mix path/paths with positional path operands");
    }

    if (mode == .none) {
        return finish_err(ev, .tar, raw.expect, try ev.arena.print(
            "tar: specify -t (list), -x (extract), or -c (create) (usage: {s})",
            .{Op.tar.usage()},
        ));
    }
    const arch_path = archive_raw orelse {
        return finish_err(ev, .tar, raw.expect, "tar: missing -f <archive> path");
    };
    const base_dir = try fs_ops.resolve_base_dir(ev, root, home_env, raw.dir);

    const gzip_read = gzip_flag or (raw.opt_gzip orelse false);
    const gzip_create = if (gzip_flag)
        true
    else if (raw.opt_gzip) |g|
        g
    else
        ends_with_gzip_ext(arch_path);

    if (mode != .list and !raw.dry) try codemode.refuse_mutating_after_read_error(ev);
    return switch (mode) {
        .none => unreachable,
        .list => exec_tar_read(
            ev,
            io,
            base_dir,
            home_env,
            raw,
            arch_path,
            null,
            gzip_read,
            false,
            false,
            strip_components,
            verbose,
            operands.items,
        ),
        .extract => exec_tar_read(
            ev,
            io,
            base_dir,
            home_env,
            raw,
            arch_path,
            change_dir,
            gzip_read,
            true,
            keep_old,
            strip_components,
            verbose,
            operands.items,
        ),
        .create => exec_tar_create(
            ev,
            io,
            base_dir,
            home_env,
            raw,
            arch_path,
            change_dir,
            gzip_create,
            operands.items,
        ),
    };
}

fn exec_tar_read(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    raw: RawCall,
    arch_raw: []const u8,
    change_dir: ?[]const u8,
    force_gzip: bool,
    do_extract: bool,
    keep_old: bool,
    strip_components: u32,
    verbose: bool,
    filters: []const []const u8,
) LuaFailure![]const Value {
    const arch_resolved = try fs_ops.resolve_and_guard(ev, io, base_dir, home_env, arch_raw, .read);
    const dest_dir = if (do_extract) blk: {
        const dst = change_dir orelse ".";
        const d_res = try fs_ops.resolve_and_guard(ev, io, base_dir, home_env, dst, .write);
        if (!raw.dry) {
            std.Io.Dir.cwd().createDirPath(io, d_res) catch |err| {
                return finish_err(
                    ev,
                    .tar,
                    raw.expect,
                    try ev.arena.print(
                        "tar: cannot create destination '{s}': {s}",
                        .{ dst, @errorName(err) },
                    ),
                );
            };
        }
        break :blk try fs_ops.canonical_target(ev.arena, io, d_res);
    } else "";

    var file = std.Io.Dir.cwd().openFile(io, arch_resolved, .{}) catch |err| {
        return finish_err(
            ev,
            .tar,
            raw.expect,
            try ev.arena.print("tar: cannot open '{s}': {s}", .{ arch_raw, @errorName(err) }),
        );
    };
    defer file.close(io);

    var magic: [2]u8 = .{ 0, 0 };
    var magic_buf: [64]u8 = undefined;
    var freader = file.reader(io, &magic_buf);
    const peeked = freader.interface.peek(2) catch &.{};
    if (peeked.len == 2) {
        magic[0] = peeked[0];
        magic[1] = peeked[1];
    }
    const is_gzip = force_gzip or (magic[0] == 0x1f and magic[1] == 0x8b);

    var file_buf: [32 * 1024]u8 = undefined;
    var reader = file.reader(io, &file_buf);
    var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var gz: std.compress.flate.Decompress = undefined;
    const tar_reader: *std.Io.Reader = if (is_gzip) blk: {
        gz = std.compress.flate.Decompress.init(&reader.interface, .gzip, &flate_buf);
        break :blk &gz.reader;
    } else &reader.interface;

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var iter = std.tar.Iterator.init(tar_reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    const entries_tbl = try value.new_table(&ev.o, ev.arena, 16, .array);
    var lines: std.ArrayList([]const u8) = .empty;
    var count: usize = 0;
    var seen_entries: usize = 0;
    var total_bytes: u64 = 0;

    const call_idx: ?u32 = if (do_extract and !raw.dry)
        try codemode.before_git_effect(ev, "tar")
    else
        null;
    var failed = true;
    defer if (call_idx) |ci| codemode.finish_git_effect(ev, ci, failed);
    const cwd = std.Io.Dir.cwd();

    while (true) {
        const entry_opt = iter.next() catch |err| {
            const msg = try ev.arena.print(
                "tar: invalid archive '{s}': {s}",
                .{ arch_raw, @errorName(err) },
            );
            return finish_err(ev, .tar, raw.expect, msg);
        };
        const entry = entry_opt orelse break;

        seen_entries += 1;
        if (seen_entries > ARCHIVE_ENTRIES_MAX) {
            const msg = try ev.arena.print(
                "tar: archive exceeds entry limit ({d})",
                .{ARCHIVE_ENTRIES_MAX},
            );
            return finish_err(ev, .tar, raw.expect, msg);
        }

        const safe_rel = (sanitize_archive_rel_path(
            ev.arena,
            entry.name,
            strip_components,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsafeArchivePath => {
                const msg = try ev.arena.print(
                    "tar: blocked unsafe path '{s}' (path traversal/absolute path)",
                    .{entry.name},
                );
                return eval.throw(ev, msg);
            },
        }) orelse continue;

        if (!matches_archive_filter(filters, safe_rel)) continue;

        count += 1;
        total_bytes += entry.size;
        if (do_extract and total_bytes > EXTRACT_BYTES_MAX) {
            const msg = try ev.arena.print(
                "tar: extracted size exceeds limit ({d} bytes)",
                .{EXTRACT_BYTES_MAX},
            );
            return finish_err(ev, .tar, raw.expect, msg);
        }

        if (do_extract) {
            const target = try prepare_extract_target(
                ev,
                io,
                .tar,
                dest_dir,
                safe_rel,
                entry.kind == .directory,
                raw.dry,
            );
            const out_path = target.out_path;

            if (entry.kind == .sym_link) {
                if (entry.link_name.len == 0 or entry.link_name[0] == '/' or
                    entry.link_name[0] == '\\' or
                    (entry.link_name.len >= 2 and entry.link_name[1] == ':'))
                {
                    const msg = try ev.arena.print(
                        "tar: blocked absolute symlink '{s}' -> '{s}'",
                        .{ safe_rel, entry.link_name },
                    );
                    return eval.throw(ev, msg);
                }
                // Reject mid-path `..` after a named segment (e.g. `l/../outside`) so an archive
                // cannot abuse a sibling symlink `l -> .` to bypass lexical path normalization.
                if (has_mid_path_parent_ref(entry.link_name)) {
                    const msg = try ev.arena.print(
                        "tar: blocked non-canonical symlink target '{s}' -> '{s}'",
                        .{ safe_rel, entry.link_name },
                    );
                    return eval.throw(ev, msg);
                }
                const link_target = try platform_paths.tool_path(
                    ev.arena,
                    target.parent,
                    home_env,
                    entry.link_name,
                );
                if (!fs_ops.is_ancestor_path(dest_dir, link_target)) {
                    const msg = try ev.arena.print(
                        "tar: blocked symlink escaping destination '{s}' -> '{s}'",
                        .{ safe_rel, entry.link_name },
                    );
                    return eval.throw(ev, msg);
                }
                const canon_link_target = try fs_ops.canonical_target(ev.arena, io, link_target);
                if (!fs_ops.is_ancestor_path(dest_dir, canon_link_target)) {
                    const msg = try ev.arena.print(
                        "tar: blocked symlink escaping destination '{s}' -> '{s}'",
                        .{ safe_rel, entry.link_name },
                    );
                    return eval.throw(ev, msg);
                }
                try fs_ops.guard_path(ev, canon_link_target, .read);
                if (!raw.dry) {
                    const exists = (fs_ops.lstat_opt(io, out_path) catch null) != null;
                    if (!exists or !keep_old) {
                        if (exists) cwd.deleteFile(io, out_path) catch |err| switch (err) {
                            error.FileNotFound => {},
                            else => return finish_err(ev, .tar, raw.expect, try ev.arena.print(
                                "tar: cannot replace '{s}': {s}",
                                .{ safe_rel, @errorName(err) },
                            )),
                        };
                        cwd.symLink(io, entry.link_name, out_path, .{}) catch |err| {
                            const msg = try ev.arena.print(
                                "tar: symlink failed for '{s}': {s}",
                                .{ safe_rel, @errorName(err) },
                            );
                            return finish_err(ev, .tar, raw.expect, msg);
                        };
                    }
                }
            } else if (entry.kind == .directory) {
                // Checked above via prepare_extract_target and has_mid_path_parent_ref.
                // Created and verified by prepare_extract_target above.
            } else if (!raw.dry) {
                const exists_st = fs_ops.lstat_opt(io, out_path) catch null;
                if (exists_st != null and keep_old) {
                    // Iterator automatically discards unread bytes on next().
                } else {
                    if (exists_st != null) cwd.deleteFile(io, out_path) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => return finish_err(ev, .tar, raw.expect, try ev.arena.print(
                            "tar: cannot replace '{s}': {s}",
                            .{ safe_rel, @errorName(err) },
                        )),
                    };
                    var out_file = cwd.createFile(io, out_path, .{ .truncate = true }) catch |err| {
                        const msg = try ev.arena.print(
                            "tar: create failed for '{s}': {s}",
                            .{ safe_rel, @errorName(err) },
                        );
                        return finish_err(ev, .tar, raw.expect, msg);
                    };
                    defer out_file.close(io);
                    var wbuf: [32 * 1024]u8 = undefined;
                    var fw = out_file.writer(io, &wbuf);
                    iter.streamRemaining(entry, &fw.interface) catch |err| {
                        const msg = try ev.arena.print(
                            "tar: write failed for '{s}': {s}",
                            .{ safe_rel, @errorName(err) },
                        );
                        return finish_err(ev, .tar, raw.expect, msg);
                    };
                    fw.interface.flush() catch |err| {
                        const msg = try ev.arena.print(
                            "tar: flush failed for '{s}': {s}",
                            .{ safe_rel, @errorName(err) },
                        );
                        return finish_err(ev, .tar, raw.expect, msg);
                    };
                    if (comptime std.Io.File.Permissions.has_executable_bit) {
                        if ((entry.mode & 0o100) != 0) {
                            const exec_mode = std.Io.File.Permissions.fromMode(0o755);
                            out_file.setPermissions(io, exec_mode) catch |err| {
                                return finish_err(ev, .tar, raw.expect, try ev.arena.print(
                                    "tar: chmod failed for '{s}': {s}",
                                    .{ safe_rel, @errorName(err) },
                                ));
                            };
                        }
                    }
                }
            }
        }

        const kind_str: []const u8 = switch (entry.kind) {
            .directory => "dir",
            .sym_link => "symlink",
            .file => "file",
        };
        const row = try value.new_table(&ev.o, ev.arena, 5, .object);
        try set_str(ev, row, "path", safe_rel);
        try set_str(ev, row, "kind", kind_str);
        try value.raw_set_str(&ev.o, ev.arena, row, "size", value.int_value(@intCast(entry.size)));
        try value.raw_set_str(&ev.o, ev.arena, row, "mode", value.int_value(@intCast(entry.mode)));
        if (entry.kind == .sym_link) try set_str(ev, row, "link_name", entry.link_name);
        try value.raw_set(
            &ev.o,
            ev.arena,
            entries_tbl,
            value.int_value(@intCast(count)),
            value.table_value(row),
        );

        if (lines.items.len < TEXT_LINES_MAX) {
            if (verbose) {
                try lines.append(
                    ev.arena,
                    try ev.arena.print("{s}\t{d}\t{s}", .{ kind_str, entry.size, safe_rel }),
                );
            } else {
                try lines.append(ev.arena, safe_rel);
            }
        }
    }

    if (filters.len > 0 and count == 0) {
        const msg = try ev.arena.print(
            "tar: no archive entries matched filter '{s}' " ++
                "(use -C <dir> or dest=\"<dir>\" to set destination directory)",
            .{filters[0]},
        );
        return finish_err(ev, .tar, raw.expect, msg);
    }
    if (count > TEXT_LINES_MAX) {
        try lines.append(
            ev.arena,
            try ev.arena.print("... ({d} more entries)", .{count - TEXT_LINES_MAX}),
        );
    }
    const text = try std.mem.join(ev.arena, "\n", lines.items);
    failed = false;
    if (raw.expect == .fail) {
        return eval.throw(ev, "tar: expected failure (expect=\"fail\"), but succeeded");
    }

    const out = try value.new_table(&ev.o, ev.arena, 8, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(true));
    try set_str(ev, out, "op", "tar");
    try set_str(ev, out, "mode", if (do_extract) "extract" else "list");
    try value.raw_set_str(&ev.o, ev.arena, out, "gzip", value.bool_value(is_gzip));
    try value.raw_set_str(&ev.o, ev.arena, out, "entries", value.table_value(entries_tbl));
    try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(@intCast(count)));
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        out,
        "total_bytes",
        value.int_value(@intCast(total_bytes)),
    );
    try value.raw_set_str(&ev.o, ev.arena, out, "dry", value.bool_value(raw.dry));
    try set_str(ev, out, "text", text);
    return lib.ret1(ev, helpers.text_result(ev, out));
}

fn write_tar_items(
    ev: *Eval,
    io: std.Io,
    raw: RawCall,
    tw: *std.tar.Writer,
    items: []const TarSrcItem,
) LuaFailure!?[]const Value {
    const cwd = std.Io.Dir.cwd();
    for (items) |it| {
        if (it.is_dir) {
            tw.writeDir(it.rel, .{}) catch |err| {
                const msg = try ev.arena.print(
                    "tar: failed writing dir '{s}': {s}",
                    .{ it.rel, @errorName(err) },
                );
                return try finish_err(ev, .tar, raw.expect, msg);
            };
        } else {
            var sf = cwd.openFile(io, it.resolved, .{}) catch |err| {
                const msg = try ev.arena.print(
                    "tar: cannot read '{s}': {s}",
                    .{ it.rel, @errorName(err) },
                );
                return try finish_err(ev, .tar, raw.expect, msg);
            };
            defer sf.close(io);
            var rbuf: [32 * 1024]u8 = undefined;
            var fr = sf.reader(io, &rbuf);
            tw.writeFile(it.rel, &fr, .{}) catch |err| {
                const msg = try ev.arena.print(
                    "tar: failed writing file '{s}': {s}",
                    .{ it.rel, @errorName(err) },
                );
                return try finish_err(ev, .tar, raw.expect, msg);
            };
        }
    }
    return null;
}

const TarSrcItem = struct {
    rel: []const u8,
    resolved: []const u8,
    is_dir: bool,
};

fn exec_tar_create(
    ev: *Eval,
    io: std.Io,
    base_dir: []const u8,
    home_env: []const u8,
    raw: RawCall,
    arch_raw: []const u8,
    change_dir: ?[]const u8,
    gzip: bool,
    operands: []const []const u8,
) LuaFailure![]const Value {
    if (operands.len == 0) {
        return finish_err(ev, .tar, raw.expect, "tar: -c requires at least one source path");
    }
    const arch_resolved = try fs_ops.resolve_and_guard(
        ev,
        io,
        base_dir,
        home_env,
        arch_raw,
        .write,
    );
    const arch_canon = try fs_ops.canonical_target(ev.arena, io, arch_resolved);
    const src_base = if (change_dir) |cd|
        try fs_ops.resolve_and_guard(ev, io, base_dir, home_env, cd, .read)
    else
        base_dir;

    var items: std.ArrayList(TarSrcItem) = .empty;
    const cwd = std.Io.Dir.cwd();

    for (operands) |op_raw| {
        const safe_rel_opt = sanitize_archive_rel_path(ev.arena, op_raw, 0) catch {
            return eval.throw(
                ev,
                try ev.arena.print(
                    "tar: source path '{s}' must be relative inside workspace",
                    .{op_raw},
                ),
            );
        };
        const resolved = try fs_ops.canonical_target(
            ev.arena,
            io,
            try fs_ops.resolve_and_guard(ev, io, src_base, home_env, op_raw, .read),
        );
        const st = (fs_ops.lstat_opt(io, resolved) catch |err| {
            return finish_err(
                ev,
                .tar,
                raw.expect,
                try ev.arena.print("tar: cannot stat '{s}': {s}", .{ op_raw, @errorName(err) }),
            );
        }) orelse {
            return finish_err(
                ev,
                .tar,
                raw.expect,
                try ev.arena.print("tar: cannot access '{s}': no such file", .{op_raw}),
            );
        };
        if (st.kind == .directory) {
            try fs_ops.guard_tree(ev, io, resolved, .read);
            const root_rel = safe_rel_opt orelse "";
            if (root_rel.len > 0) {
                try items.append(
                    ev.arena,
                    .{ .rel = root_rel, .resolved = resolved, .is_dir = true },
                );
            }
            const Frame = struct { rel: []const u8, resolved: []const u8, depth: usize };
            var stack: std.ArrayList(Frame) = .empty;
            try stack.append(ev.arena, .{ .rel = root_rel, .resolved = resolved, .depth = 0 });
            while (stack.items.len > 0) {
                const fr = stack.pop().?;
                if (fr.depth >= DEPTH_MAX) continue;
                var d = cwd.openDir(io, fr.resolved, .{ .iterate = true }) catch continue;
                defer d.close(io);
                var it = d.iterate();
                while (true) {
                    const ent = (it.next(io) catch break) orelse break;
                    if (items.items.len >= ARCHIVE_ENTRIES_MAX) {
                        return finish_err(
                            ev,
                            .tar,
                            raw.expect,
                            try ev.arena.print(
                                "tar: entry limit ({d}) exceeded",
                                .{ARCHIVE_ENTRIES_MAX},
                            ),
                        );
                    }
                    if (ent.kind == .sym_link) continue;
                    const c_rel = if (fr.rel.len == 0)
                        try ev.arena.dupe(u8, ent.name)
                    else
                        try std.fmt.allocPrint(ev.arena, "{s}/{s}", .{ fr.rel, ent.name });
                    const c_res = try std.fs.path.join(ev.arena, &.{ fr.resolved, ent.name });
                    if (std.mem.eql(u8, c_res, arch_resolved) or
                        std.mem.eql(u8, c_res, arch_canon)) continue;
                    if (ent.kind == .directory) {
                        try items.append(
                            ev.arena,
                            .{ .rel = c_rel, .resolved = c_res, .is_dir = true },
                        );
                        try stack.append(
                            ev.arena,
                            .{ .rel = c_rel, .resolved = c_res, .depth = fr.depth + 1 },
                        );
                    } else if (ent.kind == .file) {
                        try items.append(
                            ev.arena,
                            .{ .rel = c_rel, .resolved = c_res, .is_dir = false },
                        );
                    }
                }
            }
        } else if (st.kind == .file) {
            const file_rel = safe_rel_opt orelse std.fs.path.basename(op_raw);
            if (file_rel.len == 0) continue;
            if (std.mem.eql(u8, resolved, arch_resolved) or
                std.mem.eql(u8, resolved, arch_canon)) continue;
            try items.append(ev.arena, .{ .rel = file_rel, .resolved = resolved, .is_dir = false });
        }
    }

    if (!raw.dry) {
        const call_idx = try codemode.before_git_effect(ev, "tar");
        var failed = true;
        defer codemode.finish_git_effect(ev, call_idx, failed);
        if (std.fs.path.dirname(arch_resolved)) |pd| {
            cwd.createDirPath(io, pd) catch |err| {
                const msg = try ev.arena.print(
                    "tar: cannot create parent dir for '{s}': {s}",
                    .{ arch_raw, @errorName(err) },
                );
                return finish_err(ev, .tar, raw.expect, msg);
            };
        }
        var out_file = cwd.createFile(io, arch_resolved, .{ .truncate = true }) catch |err| {
            const msg = try ev.arena.print(
                "tar: cannot create '{s}': {s}",
                .{ arch_raw, @errorName(err) },
            );
            return finish_err(ev, .tar, raw.expect, msg);
        };
        defer out_file.close(io);
        var wbuf: [32 * 1024]u8 = undefined;
        var fw = out_file.writer(io, &wbuf);

        if (gzip) {
            const comp = try ev.arena.create(std.compress.flate.Compress);
            const comp_buf = try ev.arena.alloc(u8, std.compress.flate.max_window_len);
            comp.* = std.compress.flate.Compress.init(
                &fw.interface,
                comp_buf,
                .gzip,
                .default,
            ) catch |err| {
                const msg = try ev.arena.print(
                    "tar: gzip init failed for '{s}': {s}",
                    .{ arch_raw, @errorName(err) },
                );
                return finish_err(ev, .tar, raw.expect, msg);
            };
            var tw: std.tar.Writer = .{ .underlying_writer = &comp.writer };
            if (try write_tar_items(ev, io, raw, &tw, items.items)) |err_ret| return err_ret;
            tw.finishPedantically() catch |err| {
                const msg = try ev.arena.print(
                    "tar: failed finishing '{s}': {s}",
                    .{ arch_raw, @errorName(err) },
                );
                return finish_err(ev, .tar, raw.expect, msg);
            };
            comp.finish() catch |err| {
                const msg = try ev.arena.print(
                    "tar: gzip finish failed for '{s}': {s}",
                    .{ arch_raw, @errorName(err) },
                );
                return finish_err(ev, .tar, raw.expect, msg);
            };
        } else {
            var tw: std.tar.Writer = .{ .underlying_writer = &fw.interface };
            if (try write_tar_items(ev, io, raw, &tw, items.items)) |err_ret| return err_ret;
            tw.finishPedantically() catch |err| {
                const msg = try ev.arena.print(
                    "tar: failed finishing '{s}': {s}",
                    .{ arch_raw, @errorName(err) },
                );
                return finish_err(ev, .tar, raw.expect, msg);
            };
        }
        fw.interface.flush() catch |err| {
            const msg = try ev.arena.print(
                "tar: failed flushing '{s}': {s}",
                .{ arch_raw, @errorName(err) },
            );
            return finish_err(ev, .tar, raw.expect, msg);
        };
        failed = false;
    }

    const text = try ev.arena.print(
        "{s}tar: created {s} ({d} entries)",
        .{ if (raw.dry) "[dry] " else "", arch_raw, items.items.len },
    );
    if (raw.expect == .fail) {
        return eval.throw(ev, "tar: expected failure (expect=\"fail\"), but succeeded");
    }
    const out = try value.new_table(&ev.o, ev.arena, 8, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(true));
    try set_str(ev, out, "op", "tar");
    try set_str(ev, out, "mode", "create");
    try value.raw_set_str(&ev.o, ev.arena, out, "gzip", value.bool_value(gzip));
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        out,
        "count",
        value.int_value(@intCast(items.items.len)),
    );
    try value.raw_set_str(&ev.o, ev.arena, out, "dry", value.bool_value(raw.dry));
    try set_str(ev, out, "text", text);
    return lib.ret1(ev, helpers.text_result(ev, out));
}

// ============================================================================
// 6. unzip{}
// ============================================================================

fn exec_unzip(
    ev: *Eval,
    io: std.Io,
    root: []const u8,
    home_env: []const u8,
    raw: RawCall,
) LuaFailure![]const Value {
    if (raw.opt_list and raw.opt_extract) {
        return eval.throw(
            ev,
            "unzip: conflicting modes (do not set both list=true and extract=true)",
        );
    }
    var list_only = raw.opt_list;
    const explicit_extract = raw.opt_extract;
    var overwrite = raw.opt_overwrite;
    var never_overwrite = raw.opt_never_overwrite;
    var quiet = raw.opt_quiet;
    var dest_raw: []const u8 = raw.opt_dest orelse ".";
    var operands: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var stop_flags = false;
    while (i < raw.argv.len) : (i += 1) {
        const tok = raw.argv[i];
        if (!stop_flags and std.mem.eql(u8, tok, "--")) {
            stop_flags = true;
            continue;
        }
        if (!stop_flags and tok.len >= 2 and tok[0] == '-') {
            if (tok[1] == '-') {
                if (std.mem.eql(u8, tok, "--list")) {
                    if (explicit_extract) {
                        return eval.throw(
                            ev,
                            "unzip: conflicting modes (--list with extract=true)",
                        );
                    }
                    list_only = true;
                } else if (std.mem.eql(u8, tok, "--overwrite")) {
                    overwrite = true;
                    never_overwrite = false;
                } else if (std.mem.eql(u8, tok, "--never-overwrite")) {
                    never_overwrite = true;
                    overwrite = false;
                } else if (std.mem.eql(u8, tok, "--quiet")) {
                    quiet = true;
                } else if (std.mem.startsWith(u8, tok, "--directory=")) {
                    dest_raw = tok["--directory=".len..];
                } else if (std.mem.eql(u8, tok, "--directory")) {
                    i += 1;
                    if (i >= raw.argv.len) {
                        return eval.throw(
                            ev,
                            "unzip: --directory requires a destination directory",
                        );
                    }
                    dest_raw = raw.argv[i];
                } else {
                    return eval.throw(ev, try ev.arena.print(
                        "unzip: unsupported flag '{s}' " ++
                            "(supported: -l/-v/--list, -d/--directory <dir>, " ++
                            "-o/--overwrite, -n/--never-overwrite, -q/--quiet)",
                        .{tok},
                    ));
                }
                continue;
            }
            var j: usize = 1;
            while (j < tok.len) : (j += 1) {
                switch (tok[j]) {
                    'l', 'v' => {
                        if (explicit_extract) {
                            return eval.throw(
                                ev,
                                "unzip: conflicting modes (-l/-v with extract=true)",
                            );
                        }
                        list_only = true;
                    },
                    'o' => {
                        overwrite = true;
                        never_overwrite = false;
                    },
                    'n' => {
                        never_overwrite = true;
                        overwrite = false;
                    },
                    'q' => quiet = true,
                    'd' => {
                        const rest = tok[j + 1 ..];
                        if (rest.len > 0) {
                            dest_raw = rest;
                        } else {
                            i += 1;
                            if (i >= raw.argv.len) {
                                return eval.throw(
                                    ev,
                                    "unzip: -d requires a destination directory",
                                );
                            }
                            dest_raw = raw.argv[i];
                        }
                        break;
                    },
                    else => return eval.throw(ev, try ev.arena.print(
                        "unzip: unsupported flag '-{c}' " ++
                            "(supported: -l/-v/--list, -d/--directory <dir>, " ++
                            "-o/--overwrite, -n/--never-overwrite, -q/--quiet)",
                        .{tok[j]},
                    )),
                }
            }
            continue;
        }
        try operands.append(ev.arena, tok);
    }

    const arch_raw: []const u8 = if (raw.opt_file) |f| f else blk: {
        if (operands.items.len == 0) {
            return finish_err(
                ev,
                .unzip,
                raw.expect,
                try ev.arena.print(
                    "unzip: missing archive operand (usage: {s})",
                    .{Op.unzip.usage()},
                ),
            );
        }
        break :blk operands.items[0];
    };
    const pos_filters: []const []const u8 = if (raw.opt_file != null)
        operands.items
    else if (operands.items.len > 1)
        operands.items[1..]
    else
        &.{};
    if (raw.named_paths.len > 0 and pos_filters.len > 0) {
        return eval.throw(ev, "unzip: do not mix path/paths with positional entry filters");
    }
    const filters: []const []const u8 =
        if (raw.named_paths.len > 0) raw.named_paths else pos_filters;

    const base_dir = try fs_ops.resolve_base_dir(ev, root, home_env, raw.dir);
    const arch_resolved = try fs_ops.resolve_and_guard(ev, io, base_dir, home_env, arch_raw, .read);

    if (!list_only and !raw.dry) try codemode.refuse_mutating_after_read_error(ev);
    const dest_dir = if (!list_only) blk: {
        const d_res = try fs_ops.resolve_and_guard(ev, io, base_dir, home_env, dest_raw, .write);
        if (!raw.dry) {
            std.Io.Dir.cwd().createDirPath(io, d_res) catch |err| {
                return finish_err(
                    ev,
                    .unzip,
                    raw.expect,
                    try ev.arena.print(
                        "unzip: cannot create destination '{s}': {s}",
                        .{ dest_raw, @errorName(err) },
                    ),
                );
            };
        }
        break :blk try fs_ops.canonical_target(ev.arena, io, d_res);
    } else "";

    var file = std.Io.Dir.cwd().openFile(io, arch_resolved, .{}) catch |err| {
        return finish_err(
            ev,
            .unzip,
            raw.expect,
            try ev.arena.print("unzip: cannot open '{s}': {s}", .{ arch_raw, @errorName(err) }),
        );
    };
    defer file.close(io);

    var rbuf: [32 * 1024]u8 = undefined;
    var freader = file.reader(io, &rbuf);
    var iter = std.zip.Iterator.init(&freader) catch |err| {
        return finish_err(
            ev,
            .unzip,
            raw.expect,
            try ev.arena.print("unzip: invalid zip '{s}': {s}", .{ arch_raw, @errorName(err) }),
        );
    };

    const entries_tbl = try value.new_table(&ev.o, ev.arena, 16, .array);
    var lines: std.ArrayList([]const u8) = .empty;
    var count: usize = 0;
    var seen_entries: usize = 0;
    var total_bytes: u64 = 0;
    var filename_buf: [std.fs.max_path_bytes]u8 = undefined;

    const call_idx: ?u32 = if (!list_only and !raw.dry)
        try codemode.before_git_effect(ev, "unzip")
    else
        null;
    var failed = true;
    defer if (call_idx) |ci| codemode.finish_git_effect(ev, ci, failed);
    const cwd = std.Io.Dir.cwd();

    while (true) {
        const entry_opt = iter.next() catch |err| {
            const msg = try ev.arena.print(
                "unzip: corrupt archive '{s}': {s}",
                .{ arch_raw, @errorName(err) },
            );
            return finish_err(ev, .unzip, raw.expect, msg);
        };
        const entry = entry_opt orelse break;

        seen_entries += 1;
        if (seen_entries > ARCHIVE_ENTRIES_MAX) {
            const msg = try ev.arena.print(
                "unzip: archive exceeds entry limit ({d})",
                .{ARCHIVE_ENTRIES_MAX},
            );
            return finish_err(ev, .unzip, raw.expect, msg);
        }

        const raw_name = entry.getFilename(
            &freader,
            &filename_buf,
            .{ .allow_backslashes = false },
        ) catch |err| {
            const msg = try ev.arena.print(
                "unzip: blocked or invalid entry filename: {s}",
                .{@errorName(err)},
            );
            if (err == error.ZipBadFilename or err == error.ZipFilenameHasBackslash) {
                return eval.throw(ev, msg);
            }
            return finish_err(ev, .unzip, raw.expect, msg);
        };

        const is_dir = raw_name.len > 0 and raw_name[raw_name.len - 1] == '/';
        const safe_rel = (sanitize_archive_rel_path(
            ev.arena,
            raw_name,
            0,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsafeArchivePath => {
                const msg = try ev.arena.print(
                    "unzip: blocked unsafe path '{s}' (zip-slip/absolute path)",
                    .{raw_name},
                );
                return eval.throw(ev, msg);
            },
        }) orelse continue;

        if (!matches_archive_filter(filters, safe_rel)) continue;

        count += 1;
        total_bytes += entry.uncompressed_size;
        if (!list_only and total_bytes > EXTRACT_BYTES_MAX) {
            const msg = try ev.arena.print(
                "unzip: extracted size exceeds limit ({d} bytes)",
                .{EXTRACT_BYTES_MAX},
            );
            return finish_err(ev, .unzip, raw.expect, msg);
        }

        if (!list_only) {
            const target = try prepare_extract_target(
                ev,
                io,
                .unzip,
                dest_dir,
                safe_rel,
                is_dir,
                raw.dry,
            );
            const out_path = target.out_path;

            if (!raw.dry) {
                if (is_dir) {
                    // Created and verified by prepare_extract_target above.
                } else {
                    const exists = (fs_ops.lstat_opt(io, out_path) catch null) != null;
                    if (exists and never_overwrite) {
                        // Skip existing file cleanly under -n.
                    } else if (exists and !overwrite) {
                        const msg = try ev.arena.print(
                            "unzip: '{s}' already exists (pass -o to overwrite or -n to skip)",
                            .{safe_rel},
                        );
                        return finish_err(ev, .unzip, raw.expect, msg);
                    } else {
                        if (exists) cwd.deleteFile(io, out_path) catch |err| switch (err) {
                            error.FileNotFound => {},
                            else => return finish_err(ev, .unzip, raw.expect, try ev.arena.print(
                                "unzip: cannot replace '{s}': {s}",
                                .{ safe_rel, @errorName(err) },
                            )),
                        };
                        var out_file = cwd.createFile(
                            io,
                            out_path,
                            .{ .truncate = true },
                        ) catch |err| {
                            const msg = try ev.arena.print(
                                "unzip: create failed for '{s}': {s}",
                                .{ safe_rel, @errorName(err) },
                            );
                            return finish_err(ev, .unzip, raw.expect, msg);
                        };
                        defer out_file.close(io);
                        var wbuf: [32 * 1024]u8 = undefined;
                        var fw = out_file.writer(io, &wbuf);
                        entry.extractTo(&freader, &fw.interface) catch |err| {
                            const msg = try ev.arena.print(
                                "unzip: extract failed for '{s}': {s}",
                                .{ safe_rel, @errorName(err) },
                            );
                            return finish_err(ev, .unzip, raw.expect, msg);
                        };
                        fw.interface.flush() catch |err| {
                            const msg = try ev.arena.print(
                                "unzip: flush failed for '{s}': {s}",
                                .{ safe_rel, @errorName(err) },
                            );
                            return finish_err(ev, .unzip, raw.expect, msg);
                        };
                    }
                }
            }
        }

        const row = try value.new_table(&ev.o, ev.arena, 6, .object);
        try set_str(ev, row, "path", safe_rel);
        try set_str(ev, row, "kind", if (is_dir) "dir" else "file");
        try value.raw_set_str(
            &ev.o,
            ev.arena,
            row,
            "size",
            value.int_value(@intCast(entry.uncompressed_size)),
        );
        try value.raw_set_str(
            &ev.o,
            ev.arena,
            row,
            "compressed_size",
            value.int_value(@intCast(entry.compressed_size)),
        );
        try value.raw_set_str(&ev.o, ev.arena, row, "is_dir", value.bool_value(is_dir));
        try value.raw_set(
            &ev.o,
            ev.arena,
            entries_tbl,
            value.int_value(@intCast(count)),
            value.table_value(row),
        );

        if (!quiet and lines.items.len < TEXT_LINES_MAX) {
            if (list_only) {
                try lines.append(
                    ev.arena,
                    try ev.arena.print("{d}\t{s}", .{ entry.uncompressed_size, safe_rel }),
                );
            } else {
                try lines.append(ev.arena, safe_rel);
            }
        }
    }

    if (filters.len > 0 and count == 0) {
        const msg = try ev.arena.print(
            "unzip: no entries matched filter '{s}' " ++
                "(use -d <dir> or dest=\"<dir>\" to set destination directory)",
            .{filters[0]},
        );
        return finish_err(ev, .unzip, raw.expect, msg);
    }
    if (!quiet and count > TEXT_LINES_MAX) {
        try lines.append(
            ev.arena,
            try ev.arena.print("... ({d} more entries)", .{count - TEXT_LINES_MAX}),
        );
    }
    const text = if (quiet)
        try ev.arena.print("unzip: {d} entries", .{count})
    else
        try std.mem.join(ev.arena, "\n", lines.items);

    failed = false;
    if (raw.expect == .fail) {
        return eval.throw(ev, "unzip: expected failure (expect=\"fail\"), but succeeded");
    }

    const out = try value.new_table(&ev.o, ev.arena, 8, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ok", value.bool_value(true));
    try set_str(ev, out, "op", "unzip");
    try set_str(ev, out, "mode", if (list_only) "list" else "extract");
    try value.raw_set_str(&ev.o, ev.arena, out, "entries", value.table_value(entries_tbl));
    try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(@intCast(count)));
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        out,
        "total_bytes",
        value.int_value(@intCast(total_bytes)),
    );
    try value.raw_set_str(&ev.o, ev.arena, out, "dry", value.bool_value(raw.dry));
    try set_str(ev, out, "text", text);
    return lib.ret1(ev, helpers.text_result(ev, out));
}

const testing = std.testing;

test "fs_utils: a size in bytes has the unit of its power of 1024" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { bytes: u64, want: []const u8 }{
        .{ .bytes = 1023, .want = "1023 B" },
        .{ .bytes = 3000, .want = "2.9 KiB" },
        .{ .bytes = 1024 * 1024, .want = "1.0 MiB" },
        .{ .bytes = 5 << 40, .want = "5.0 TiB" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.want, try format_human_bytes(arena, case.bytes));
    }
}
test "fs_utils: sanitize_archive_rel_path blocks zip-slip and strips components" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectError(
        error.UnsafeArchivePath,
        sanitize_archive_rel_path(a, "../escape.txt", 0),
    );
    try testing.expectError(error.UnsafeArchivePath, sanitize_archive_rel_path(a, "a/../../b", 0));
    try testing.expectError(
        error.UnsafeArchivePath,
        sanitize_archive_rel_path(a, "/etc/passwd", 0),
    );
    try testing.expectError(
        error.UnsafeArchivePath,
        sanitize_archive_rel_path(a, "C:/Windows/win.ini", 0),
    );
    try testing.expectError(error.UnsafeArchivePath, sanitize_archive_rel_path(a, "a\x00b", 0));

    const clean = (try sanitize_archive_rel_path(a, "./pkg/src/main.zig", 0)).?;
    try testing.expectEqualStrings("pkg/src/main.zig", clean);

    const stripped = (try sanitize_archive_rel_path(a, "pkg/src/main.zig", 1)).?;
    try testing.expectEqualStrings("src/main.zig", stripped);

    const skipped = try sanitize_archive_rel_path(a, "pkg/", 1);
    try testing.expect(skipped == null);
}
