//! Cross-project codemode validation & prompt questionnaire harness.
//!
//!   zig build codemode_eval -- --list
//!   zig build codemode_eval -- --prompt-stats [--dump-prompt PATH]
//!   zig build codemode_eval -- --suite probe|ymir|10tei|ols|natural|all
//!       [--task ID] [--model SPEC] [--thinking LEVEL] [--bin PATH] [--out DIR]
//!
//! Persists the canonical cross-project validation tasks across Ymir (Zig), ../10tei (Elixir /
//! Svelte / Go), external OLS repo, and read-only prompt-eval questionnaires so regressions and
//! API friction can be re-tested across models on demand.
const std = @import("std");
const Io = std.Io;
const ymir_server = @import("ymir_server");
const desc_mod = ymir_server.codemode_description;

const Suite = enum {
    probe,
    ymir,
    @"10tei",
    odin,
    natural,
};

const Task = struct {
    id: []const u8,
    suite: Suite,
    dir: []const u8,
    mode: []const u8,
    prompt: []const u8,
};

const TASKS = [_]Task{
    .{
        .id = "probe-collection-api",
        .suite = .probe,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\Do NOT inspect repository files, do NOT run tools, and do NOT execute scripts.
        \\Based SOLELY on your codemode tool description, write the exact minimal Lua codemode script
        \\you would send for EACH of the 6 tasks below, then add an "API friction:" section noting
        \\anything ambiguous, missing, or awkward (or "API friction: none").
        \\
        \\1. Find the 10 largest .zig files in src/ with >300 lines, returning only path and lines sorted descending.
        \\2. In ui/ (excluding *_test.zig), aggregate all AST function calls by callee with call count,
        \\   distinct file count, and non-test call count (count_if), top 20 sorted by call count desc.
        \\3. Find top-level functions in server/src/codemode/ that have zero AST calls anywhere in server/src/
        \\   (using anti_join on name vs leaf).
        \\4. Search comments and strings for TODO/FIXME with a named capture (?<tag>TODO|FIXME) across src/,
        \\   excluding test files, and aggregate counts by tag and path.
        \\5. Safely rename AST references of old_helper to new_helper across server/src/ (excluding tests)
        \\   and run check{} on the modified files in the same call.
        \\6. Query open items from db{from="backlog"} containing "[ui]", returning id and text, first 20.
        ,
    },
    .{
        .id = "ymir-lazy-explore",
        .suite = .ymir,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\In 1-2 codemode calls, explain how lazy collection pushdown works in server/src/codemode/lazy_collection.zig:
        \\which sources are lazy, which Collection methods push down, and what forces materialization.
        \\Cite exact file:line facts and end with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "ymir-titan-calls",
        .suite = .ymir,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\In 1 codemode call, find the top 15 called functions in ui/ (excluding *_test.zig) with call count,
        \\distinct file count, and total call count across ui/. Return a concise table and end with
        \\"API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "ymir-deadcode-join",
        .suite = .ymir,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\In 1 codemode call, find top-level functions in server/src/codemode/ whose name never appears as
        \\a call leaf in server/src/ (excluding *_test.zig). Report total count, first 15 names with path:line,
        \\and end with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "ymir-multi-agg",
        .suite = .ymir,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\In 1 codemode call (leveraging shared-scan batching), compute:
        \\(a) file count and total lines grouped by ext across server/src/, top 5 by lines;
        \\(b) symbol definition counts grouped by kind across server/src/codemode/.
        \\End with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "10tei-elixir-domains",
        .suite = .@"10tei",
        .dir = "../10tei/hidro_holic_phoenix",
        .mode = "read-only",
        .prompt =
        \\In 1-2 codemode calls, map the Elixir codebase structure in lib/:
        \\(a) top 10 files by line count in lib/;
        \\(b) top 15 imported/used/aliased modules (using symbols{kind="imports"}:agg or :top);
        \\(c) count of definitions by kind in lib/.
        \\End with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "10tei-grep-agg",
        .suite = .@"10tei",
        .dir = "../10tei/hidro_holic_phoenix",
        .mode = "read-only",
        .prompt =
        \\In 1 codemode call, use grep{} + Collection methods (:where/:agg/:top) over lib/ to extract
        \\all `use <Mod>` declarations with a named capture (?<mod>[A-Za-z0-9_.]+), and list the top 15
        \\most-used modules with count and distinct file count.
        \\End with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "10tei-refactor-dry",
        .suite = .@"10tei",
        .dir = "../10tei/hidro_holic_phoenix",
        .mode = "full",
        .prompt =
        \\Do NOT modify files on disk (pass dry=true on every edit/rename).
        \\In 1-2 codemode calls, find a frequently referenced helper function in lib/, inspect its definition
        \\with symbols{body=true}, and run a DRY-RUN (:rename("tmp_renamed", {dry=true}) or :edit{dry=true})
        \\to report how many files and occurrences would change.
        \\End with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "odin-ols-calls",
        .suite = .odin,
        .dir = "../odin/ols",
        .mode = "read-only",
        .prompt =
        \\In 1 codemode call over src/, compute:
        \\(a) top 15 called procedures (symbols{kind="calls"}:agg("leaf", ...));
        \\(b) count of top-level defs in src/server/ not called anywhere in src/ (via :anti_join on name vs leaf),
        \\    listing 10 examples with path:line.
        \\End with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "odin-ols-explore",
        .suite = .odin,
        .dir = "../odin/ols",
        .mode = "read-only",
        .prompt =
        \\In 1-2 codemode calls over src/, find the definition (body=true) and callers (kind="callers")
        \\of `resolve_type_expression` or `build_index` in src/, summarizing its signature, file:line,
        \\and top calling files. End with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "odin-ols-refactor-dry",
        .suite = .odin,
        .dir = "../odin/ols",
        .mode = "full",
        .prompt =
        \\Do NOT modify files on disk (pass dry=true on every edit/rename).
        \\In 1-2 codemode calls over src/, find references to `build_index` (or another multi-file proc)
        \\with symbols{kind="refs"} and run a DRY-RUN :rename("build_index_v2", {dry=true, max_files=30})
        \\reporting exact files and edit counts. End with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "natural-nvim-top-fns",
        .suite = .natural,
        .dir = "~/.config/nvim",
        .mode = "read-only",
        .prompt = "me fale as funcoes mais usadas do nvim nesse repo",
    },
    .{
        .id = "natural-ymir-deadcode",
        .suite = .natural,
        .dir = ".",
        .mode = "read-only",
        .prompt = "Quais funções top-level em server/src/codemode/ não são chamadas em nenhum lugar de server/src/ (excluindo arquivos de teste)? Dê a contagem total e os 15 primeiros exemplos com arquivo:linha.",
    },
    .{
        .id = "natural-10tei-map",
        .suite = .natural,
        .dir = "../10tei/hidro_holic_phoenix",
        .mode = "read-only",
        .prompt = "Mapeie a estrutura Elixir em lib/: (a) top 10 maiores arquivos por linhas, (b) top 15 módulos mais importados/usados/aliased, (c) contagem de definições por tipo (def, defp, defmodule, etc).",
    },
    .{
        .id = "natural-odin-calls",
        .suite = .natural,
        .dir = "../odin/ols",
        .mode = "read-only",
        .prompt = "Em src/, quais são as 15 procedures mais chamadas (com total de chamadas e nº de arquivos) e quantas definições top-level em src/server/ não são chamadas em nenhum lugar de src/ (liste 10 exemplos com arquivo:linha)?",
    },
};

const USAGE =
    \\usage: zig build codemode_eval -- [OPTIONS]
    \\  --list                     List all stored suites and cross-project tasks
    \\  --prompt-stats             Print exact byte & token estimates of built codemode prompts
    \\  --dump-prompt PATH         Write main (+check+tests) codemode description to PATH
    \\  --suite NAME               Run suite: probe | ymir | 10tei | odin | natural | all
    \\  --task ID                  Run a single task ID
    \\  --model SPEC               Model spec (default: claude-subscription/claude-sonnet-5-5)
    \\  --thinking LEVEL           Thinking effort: low|medium|high (default: low)
    \\  --bin PATH                 Path to ymir-server binary (default: ./zig-out/bin/ymir-server)
    \\  --out DIR                  Output dir for logs & report (default: .ymir/local/runs/codemode-eval)
    \\
;

fn print_prompt_stats(arena: std.mem.Allocator, io: Io, out: *Io.Writer, dump_path: ?[]const u8) !void {
    const cases = [_]struct { label: []const u8, opts: desc_mod.Options }{
        .{ .label = "main (bare)", .opts = .{ .form = .main } },
        .{ .label = "main + check + tests", .opts = .{ .form = .main, .has_check = true, .has_tests = true } },
        .{ .label = "subagent (report)", .opts = .{ .form = .subagent, .report = true } },
        .{ .label = "oracle (read-only)", .opts = .{ .form = .oracle } },
    };
    try out.print("Codemode tool description payload sizes:\n", .{});
    for (cases) |c| {
        const text = try desc_mod.build(arena, c.opts);
        const est_toks = (text.len + 3) / 4;
        try out.print("  {s:<22} {d:>6} B  (~{d} tok)\n", .{ c.label, text.len, est_toks });
        if (dump_path) |dp| {
            if (std.mem.eql(u8, c.label, "main + check + tests")) {
                try Io.Dir.cwd().writeFile(io, .{ .sub_path = dp, .data = text });
                try out.print("  dumped to {s}\n", .{dp});
            }
        }
    }
}

fn resolve_dir(arena: std.mem.Allocator, raw: []const u8, home: ?[]const u8) ![]const u8 {
    if (std.mem.startsWith(u8, raw, "~/")) {
        if (home) |h| return std.fmt.allocPrint(arena, "{s}/{s}", .{ h, raw[2..] });
    }
    return raw;
}

fn dir_exists(io: Io, path: []const u8) bool {
    var d = Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const home = init.environ_map.get("HOME");

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_file.interface;
    defer out.flush() catch |e| std.debug.print("stdout flush: {t}\n", .{e});

    var stderr_buf: [2048]u8 = undefined;
    var stderr_file = Io.File.stderr().writer(io, &stderr_buf);
    const err = &stderr_file.interface;
    defer err.flush() catch |e| std.debug.print("stderr flush: {t}\n", .{e});

    var do_list = false;
    var do_stats = false;
    var dump_path: ?[]const u8 = null;
    var suite_arg: ?[]const u8 = null;
    var task_arg: ?[]const u8 = null;
    var model: []const u8 = "claude-subscription/claude-sonnet-5-5";
    var thinking: []const u8 = "low";
    var bin_path: []const u8 = "./zig-out/bin/ymir-server";
    var out_dir: []const u8 = ".ymir/local/runs/codemode-eval";

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            try out.writeAll(USAGE);
            return 0;
        } else if (std.mem.eql(u8, a, "--list")) {
            do_list = true;
        } else if (std.mem.eql(u8, a, "--prompt-stats")) {
            do_stats = true;
        } else if (std.mem.eql(u8, a, "--dump-prompt") and i + 1 < args.len) {
            i += 1;
            dump_path = args[i];
            do_stats = true;
        } else if (std.mem.eql(u8, a, "--suite") and i + 1 < args.len) {
            i += 1;
            suite_arg = args[i];
        } else if (std.mem.eql(u8, a, "--task") and i + 1 < args.len) {
            i += 1;
            task_arg = args[i];
        } else if (std.mem.eql(u8, a, "--model") and i + 1 < args.len) {
            i += 1;
            model = args[i];
        } else if (std.mem.eql(u8, a, "--thinking") and i + 1 < args.len) {
            i += 1;
            thinking = args[i];
        } else if (std.mem.eql(u8, a, "--bin") and i + 1 < args.len) {
            i += 1;
            bin_path = args[i];
        } else if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            i += 1;
            out_dir = args[i];
        } else {
            try err.print("unknown argument: {s}\n{s}", .{ a, USAGE });
            return 2;
        }
    }

    if (!do_list and !do_stats and suite_arg == null and task_arg == null) {
        try out.writeAll(USAGE);
        return 0;
    }

    if (do_stats) {
        try print_prompt_stats(arena, io, out, dump_path);
    }

    if (do_list) {
        try out.print("Saved cross-project codemode eval tasks ({d}):\n", .{TASKS.len});
        for (TASKS) |t| {
            const dir_path = try resolve_dir(arena, t.dir, home);
            const avail = if (dir_exists(io, dir_path)) "ok" else "missing";
            try out.print("  [{s:<7}] {s:<22} dir={s:<30} ({s}) mode={s}\n", .{
                @tagName(t.suite), t.id, t.dir, avail, t.mode,
            });
        }
    }

    if (suite_arg == null and task_arg == null) return 0;

    try Io.Dir.cwd().createDirPath(io, out_dir);
    var ran: u32 = 0;
    var passed: u32 = 0;
    var skipped: u32 = 0;

    for (TASKS) |t| {
        if (task_arg) |tid| {
            if (!std.mem.eql(u8, t.id, tid)) continue;
        } else if (suite_arg) |sa| {
            if (!std.mem.eql(u8, sa, "all") and !std.mem.eql(u8, sa, @tagName(t.suite))) continue;
        }
        const dir_path = try resolve_dir(arena, t.dir, home);
        if (!dir_exists(io, dir_path)) {
            try out.print("SKIP {s} (missing dir {s})\n", .{ t.id, t.dir });
            skipped += 1;
            continue;
        }
        ran += 1;
        try out.print("RUN  {s} [{s}] model={s} thinking={s} ... ", .{ t.id, t.dir, model, thinking });
        try out.flush();
        const t0 = Io.Timestamp.now(io, .awake);
        const argv = [_][]const u8{
            bin_path,
            "-p",
            t.prompt,
            "--dir",
            dir_path,
            "--model",
            model,
            "--thinking",
            thinking,
            "--mode",
            t.mode,
            "--output-format",
            "json",
            "--no-session",
        };
        const res = try std.process.run(arena, io, .{
            .argv = &argv,
            .stdout_limit = .limited(2 << 20),
            .stderr_limit = .limited(512 << 10),
        });
        const elapsed_ms: i64 = @intCast(@divTrunc(t0.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
        const ok = switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (ok) passed += 1;
        const log_path = try std.fmt.allocPrint(arena, "{s}/{s}.json", .{ out_dir, t.id });
        try Io.Dir.cwd().writeFile(io, .{
            .sub_path = log_path,
            .data = if (res.stdout.len > 0) res.stdout else res.stderr,
        });
        try out.print("{s} ({d} ms) -> {s}\n", .{ if (ok) "OK" else "FAIL", elapsed_ms, log_path });
    }
    try out.print("Summary: {d}/{d} passed, {d} skipped\n", .{ passed, ran, skipped });
    return if (passed == ran) 0 else 1;
}
