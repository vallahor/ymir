//! Deterministic, model-free GUI QA & layout-fuzz driver (`zig build gui_qa`).
//!
//! Drives `ymir_app` and `ymui` directly in-process (zero LLM calls, zero GPU/SDL dependency)
//! across synthetic scenarios, viewports, UI scales, and seeded PRNG hover/click/scroll/resize
//! sequences.

const std = @import("std");
const qa = @import("qa_audit");

pub const std_options: std.Options = .{
    .log_level = .warn,
};

const Flag = enum(u8) {
    seed,
    steps,
    scenario,
    max_hover,
    no_hover,
    strict,
    help,
};

const flag_map = std.StaticStringMap(Flag).initComptime(.{
    .{ "--seed", .seed },
    .{ "--steps", .steps },
    .{ "--scenario", .scenario },
    .{ "--max-hover", .max_hover },
    .{ "--no-hover", .no_hover },
    .{ "--strict", .strict },
    .{ "--help", .help },
    .{ "-h", .help },
});

const CliOptions = struct {
    seed: u64 = qa.DEFAULT_SEED,
    steps: u32 = qa.FUZZ_STEPS_DEFAULT,
    max_hover: u32 = qa.HOVER_TARGETS_DEFAULT,
    sweep_hover: bool = true,
    strict: bool = false,
    scenario: ?qa.Scenario = null,
    show_help: bool = false,
};

const ParseError = error{
    UnknownFlag,
    MissingValue,
    InvalidNumber,
    UnknownScenario,
};

fn parse_args(args: []const []const u8) ParseError!CliOptions {
    var opts: CliOptions = .{};
    var idx: usize = 1;
    while (idx < args.len) : (idx += 1) {
        const raw = args[idx];
        const eq = std.mem.findScalar(u8, raw, '=');
        const key = if (eq) |pos| raw[0..pos] else raw;
        const inline_val = if (eq) |pos| raw[pos + 1 ..] else null;
        const flag = flag_map.get(key) orelse return error.UnknownFlag;
        switch (flag) {
            .help => opts.show_help = true,
            .no_hover => opts.sweep_hover = false,
            .strict => opts.strict = true,
            .seed => {
                const text = inline_val orelse next_arg(args, &idx) orelse return error.MissingValue;
                opts.seed = std.fmt.parseInt(u64, text, 0) catch return error.InvalidNumber;
            },
            .steps => {
                const text = inline_val orelse next_arg(args, &idx) orelse return error.MissingValue;
                opts.steps = std.fmt.parseInt(u32, text, 10) catch return error.InvalidNumber;
            },
            .max_hover => {
                const text = inline_val orelse next_arg(args, &idx) orelse return error.MissingValue;
                opts.max_hover = std.fmt.parseInt(u32, text, 10) catch return error.InvalidNumber;
            },
            .scenario => {
                const text = inline_val orelse next_arg(args, &idx) orelse return error.MissingValue;
                opts.scenario = std.meta.stringToEnum(qa.Scenario, text) orelse
                    return error.UnknownScenario;
            },
        }
    }
    return opts;
}

fn next_arg(args: []const []const u8, idx: *usize) ?[]const u8 {
    if (idx.* + 1 >= args.len) return null;
    idx.* += 1;
    return args[idx.*];
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("gui_qa: {t}", .{err});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    const out = &stdout.interface;

    const cli = parse_args(args) catch |err| {
        var err_buf: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &err_buf);
        try stderr.interface.print(
            "gui_qa: {t}\nusage: gui_qa [--seed=N] [--steps=N] [--scenario=NAME] " ++
                "[--max-hover=N] [--no-hover] [--strict]\n",
            .{err},
        );
        try stderr.interface.flush();
        return 2;
    };

    if (cli.show_help) {
        try out.writeAll(
            "usage: gui_qa [--seed=N] [--steps=N] [--scenario=NAME] [--max-hover=N] " ++
                "[--no-hover] [--strict]\n" ++
                "scenarios: empty_session, rich_conversation, sidebar_subagents_btw, " ++
                "right_dock_panels, topbar_crumbs, settings_tabs, command_palette\n",
        );
        try out.flush();
        return 0;
    }

    var single_scenario: [1]qa.Scenario = undefined;
    const scenarios: []const qa.Scenario = if (cli.scenario) |sc| blk: {
        single_scenario[0] = sc;
        break :blk &single_scenario;
    } else std.enums.values(qa.Scenario);

    const summary = try qa.run_suite(init.gpa, .{
        .seed = cli.seed,
        .fuzz_steps = cli.steps,
        .scenarios = scenarios,
        .sweep_hover = cli.sweep_hover,
        .audit = .{
            .max_hover_targets = cli.max_hover,
            .strict = cli.strict,
        },
    });
    try summary.write(out);
    try out.flush();
    return if (summary.ok()) 0 else 1;
}

test "gui_qa cli: parses seed, steps, scenario, and flags" {
    const argv = [_][]const u8{
        "gui_qa",
        "--seed=1337",
        "--steps",
        "12",
        "--scenario=settings_tabs",
        "--no-hover",
        "--strict",
    };
    const opts = try parse_args(&argv);
    try std.testing.expectEqual(@as(u64, 1337), opts.seed);
    try std.testing.expectEqual(@as(u32, 12), opts.steps);
    try std.testing.expectEqual(@as(?qa.Scenario, .settings_tabs), opts.scenario);
    try std.testing.expect(!opts.sweep_hover);
    try std.testing.expect(opts.strict);
}
