//! Tier-3 bundled declarative `.zon` workflows.
//!
//! Resolution precedence:
//! `<workspace>/.ymir/workflows/<name>.{zon,lua}` > `<home>/.ymir/workflows/<name>.{zon,lua}`
//! > bundled Tier-3 `.zon` defaults here.
//!
//! Every bundled entry is pure declarative `.zon` parsed natively at runtime by
//! `zon_workflow.parse_and_compile` (no Zig compiler needed on target machines).

const std = @import("std");
const testing = std.testing;
const LuaParser = @import("../lua/parser.zig");
const zon_workflow = @import("zon_workflow.zig");

pub const Entry = struct {
    name: []const u8,
    source: []const u8,
};

pub const ENTRIES = [_]Entry{
    .{ .name = "design", .source = DESIGN_ZON },
    .{ .name = "docs", .source = DOCS_ZON },
    .{ .name = "fanout", .source = FANOUT_ZON },
    .{ .name = "investigate", .source = INVESTIGATE_ZON },
    .{ .name = "issue_factory", .source = ISSUE_FACTORY_ZON },
    .{ .name = "lane", .source = LANE_ZON },
    .{ .name = "review", .source = REVIEW_ZON },
    .{ .name = "review_panel", .source = REVIEW_PANEL_ZON },
    .{ .name = "solo", .source = SOLO_ZON },
    .{ .name = "tdd", .source = TDD_ZON },
};

pub fn lookup(name: []const u8) ?Entry {
    for (ENTRIES) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

const SOLO_ZON =
    \\.{
    \\    .name = "solo",
    \\    .description = "Single code agent followed by deterministic check and bounded rework",
    \\    .when = "Small self-contained code change or bugfix needing check verification",
    \\    .tags = .{ "code", "single", "fast" },
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Task brief to implement", .required = true },
    \\    },
    \\    .max_revisions = 2,
    \\    .entry = "code",
    \\    .stages = .{
    \\        .{
    \\            .id = "code",
    \\            .kind = .agent,
    \\            .role = .code,
    \\            .worktree = true,
    \\            .task = "{task}\n{feedback}",
    \\            .on_ok = "verify",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "verify",
    \\            .kind = .check,
    \\            .of = "code",
    \\            .on_ok = "done",
    \\            .on_fail = "code",
    \\        },
    \\    },
    \\}
;

const LANE_ZON =
    \\.{
    \\    .name = "lane",
    \\    .description = "Implement in worktree, check, and run independent review with rework",
    \\    .when = "Standard feature or fix needing isolated code, check, and independent review",
    \\    .tags = .{ "code", "review", "lane", "default" },
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Brief and acceptance checks", .required = true },
    \\    },
    \\    .max_revisions = 2,
    \\    .entry = "implement",
    \\    .stages = .{
    \\        .{
    \\            .id = "implement",
    \\            .kind = .agent,
    \\            .role = .code,
    \\            .worktree = true,
    \\            .task = "{task}\n{feedback}",
    \\            .on_ok = "verify",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "verify",
    \\            .kind = .check,
    \\            .of = "implement",
    \\            .on_ok = "review",
    \\            .on_fail = "implement",
    \\        },
    \\        .{
    \\            .id = "review",
    \\            .kind = .agent,
    \\            .role = .review,
    \\            .of = "implement",
    \\            .task = "Independent diff review for: {task}",
    \\            .on_ok = "done",
    \\            .on_fail = "implement",
    \\        },
    \\    },
    \\}
;

const REVIEW_ZON =
    \\.{
    \\    .name = "review",
    \\    .description = "Single independent read-only code review",
    \\    .when = "Review an existing diff, commit, branch, or PR without modifying files",
    \\    .tags = .{ "review", "readonly" },
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Review target and bar", .required = true },
    \\    },
    \\    .max_revisions = 0,
    \\    .stages = .{
    \\        .{
    \\            .id = "review",
    \\            .kind = .agent,
    \\            .role = .review,
    \\            .task = "{task}",
    \\            .on_ok = "done",
    \\            .on_fail = "block",
    \\        },
    \\    },
    \\}
;

const REVIEW_PANEL_ZON =
    \\.{
    \\    .name = "review_panel",
    \\    .description = "Parallel 3-lens review (policy/security, tests, behavior)",
    \\    .when = "High-risk or large change needing multi-perspective parallel review",
    \\    .tags = .{ "review", "parallel", "security", "panel" },
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Target diff to review", .required = true },
    \\    },
    \\    .max_revisions = 0,
    \\    .entry = "panel",
    \\    .stages = .{
    \\        .{
    \\            .id = "panel",
    \\            .kind = .parallel,
    \\            .policy = .all_ok,
    \\            .branches = .{
    \\                .{
    \\                    .id = "policy",
    \\                    .role = .review,
    \\                    .task = "Policy, security, and boundary review for: {task}",
    \\                },
    \\                .{
    \\                    .id = "tests",
    \\                    .role = .review,
    \\                    .task = "Test coverage and edge-case regression review for: {task}",
    \\                },
    \\                .{
    \\                    .id = "behavior",
    \\                    .role = .review,
    \\                    .task = "Correctness, invariants, and behavior review for: {task}",
    \\                },
    \\            },
    \\            .on_ok = "done",
    \\            .on_fail = "block",
    \\        },
    \\    },
    \\}
;

const INVESTIGATE_ZON =
    \\.{
    \\    .name = "investigate",
    \\    .description = "Read-only root-cause investigation and evidence gathering",
    \\    .when = "Diagnose a bug, trace an architecture path, or answer a deep codebase question",
    \\    .tags = .{ "investigate", "readonly", "debug" },
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Question or symptom", .required = true },
    \\    },
    \\    .max_revisions = 0,
    \\    .stages = .{
    \\        .{
    \\            .id = "investigate",
    \\            .kind = .agent,
    \\            .role = .investigate,
    \\            .task = "{task}",
    \\            .on_ok = "done",
    \\            .on_fail = "block",
    \\        },
    \\    },
    \\}
;

const DESIGN_ZON =
    \\.{
    \\    .name = "design",
    \\    .description = "Architecture design exploration followed by human approval gate",
    \\    .when = "Design a new subsystem or risky refactor requiring sign-off before coding",
    \\    .tags = .{ "design", "architecture", "gate" },
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Design goal and constraints", .required = true },
    \\    },
    \\    .max_revisions = 1,
    \\    .entry = "propose",
    \\    .stages = .{
    \\        .{
    \\            .id = "propose",
    \\            .kind = .agent,
    \\            .role = .design,
    \\            .task = "Design proposal for: {task}\n{feedback}",
    \\            .on_ok = "approve",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "approve",
    \\            .kind = .gate,
    \\            .question = "Approve design proposal?\n{stage.propose}",
    \\            .options = .{ "approve", "revise", "abort" },
    \\            .approve = "approve",
    \\            .next = "result.answer == 'revise' and 'propose' or (ok and 'done' or 'block')",
    \\            .on_ok = "done",
    \\            .on_fail = "block",
    \\        },
    \\    },
    \\}
;

const DOCS_ZON =
    \\.{
    \\    .name = "docs",
    \\    .description = "Documentation author stage in an isolated worktree",
    \\    .when = "Write or update docs, guides, specs, or reference markdown",
    \\    .tags = .{ "docs", "writing" },
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Docs scope and files", .required = true },
    \\    },
    \\    .max_revisions = 0,
    \\    .stages = .{
    \\        .{
    \\            .id = "write_docs",
    \\            .kind = .agent,
    \\            .role = .docs,
    \\            .worktree = true,
    \\            .task = "{task}",
    \\            .on_ok = "done",
    \\            .on_fail = "block",
    \\        },
    \\    },
    \\}
;

const TDD_ZON =
    \\.{
    \\    .name = "tdd",
    \\    .description = "Red-Green-Refactor: failing test, minimal fix, check, and review",
    \\    .when = "Bugfix requiring red-then-green test proof before implementation",
    \\    .tags = .{ "tdd", "red-green", "fix", "review" },
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Bug or behavior to fix", .required = true },
    \\    },
    \\    .max_revisions = 2,
    \\    .entry = "red_test",
    \\    .stages = .{
    \\        .{
    \\            .id = "red_test",
    \\            .kind = .agent,
    \\            .role = .code,
    \\            .worktree = true,
    \\            .task = "Write a failing regression test ONLY (no fix yet) for: {task}",
    \\            .on_ok = "green_impl",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "green_impl",
    \\            .kind = .agent,
    \\            .role = .fix,
    \\            .of = "red_test",
    \\            .worktree = true,
    \\            .task = "Implement the minimal fix so the test passes for: {task}\n{feedback}",
    \\            .on_ok = "verify",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "verify",
    \\            .kind = .check,
    \\            .of = "green_impl",
    \\            .on_ok = "review",
    \\            .on_fail = "green_impl",
    \\        },
    \\        .{
    \\            .id = "review",
    \\            .kind = .agent,
    \\            .role = .review,
    \\            .of = "green_impl",
    \\            .task = "Review red-green fix and regression test for: {task}",
    \\            .on_ok = "done",
    \\            .on_fail = "green_impl",
    \\        },
    \\    },
    \\}
;

const FANOUT_ZON =
    \\.{
    \\    .name = "fanout",
    \\    .description = "Run slices through nested lane workflows, then final review",
    \\    .when = "Multi-slice change running a lane workflow per slice plus final review",
    \\    .tags = .{ "fanout", "multi-slice", "orchestrate" },
    \\    .inputs = .{
    \\        .{ .name = "slices", .description = "List of slice task strings", .required = false },
    \\        .{ .name = "task", .description = "Overall goal description", .required = true },
    \\    },
    \\    .max_revisions = 1,
    \\    .entry = "slices_loop",
    \\    .stages = .{
    \\        .{
    \\            .id = "slices_loop",
    \\            .kind = .loop,
    \\            .foreach = "args.slices or { args.task }",
    \\            .max_iterations = 16,
    \\            .workflow = "lane",
    \\            .args = "{ task = ctx.item }",
    \\            .on_ok = "final_review",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "final_review",
    \\            .kind = .agent,
    \\            .role = .review,
    \\            .task = "Final integration review for: {task}\n{stage.slices_loop}",
    \\            .on_ok = "done",
    \\            .on_fail = "block",
    \\        },
    \\    },
    \\}
;

const ISSUE_FACTORY_ZON =
    \\.{
    \\    .name = "issue_factory",
    \\    .description = "Factory loop: process each issue via nested lane workflow",
    \\    .when = "Process a batch of issues autonomously with per-issue lane verification",
    \\    .tags = .{ "factory", "issues", "loop", "autonomous" },
    \\    .inputs = .{
    \\        .{ .name = "issues", .description = "Issue briefs list", .required = false },
    \\        .{ .name = "task", .description = "Fallback single issue brief", .required = false },
    \\    },
    \\    .max_revisions = 0,
    \\    .entry = "prepare_queue",
    \\    .stages = .{
    \\        .{
    \\            .id = "prepare_queue",
    \\            .kind = .script,
    \\            .script = "local q=args.issues or {args.task}; ctx.queue=q; return #q>0",
    \\            .on_ok = "process_issues",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "process_issues",
    \\            .kind = .loop,
    \\            .foreach = "ctx.queue",
    \\            .max_iterations = 32,
    \\            .workflow = "lane",
    \\            .args = "{ task = ctx.item }",
    \\            .on_ok = "done",
    \\            .on_fail = "block",
    \\        },
    \\    },
    \\}
;

test "bundled: every default .zon workflow parses, validates, and compiles to valid Lua 5.4" {
    const gpa = testing.allocator;
    try testing.expect(ENTRIES.len >= 8);
    for (ENTRIES) |entry| {
        var meta = try zon_workflow.parse_meta(gpa, entry.source, entry.name);
        defer meta.deinit(gpa);
        switch (meta) {
            .ok => |m| {
                try testing.expectEqualStrings(entry.name, m.name);
                try testing.expect(m.description.len > 0);
                try testing.expect(m.when.len > 0);
                try testing.expect(m.stage_count > 0);
            },
            .invalid => |msg| {
                std.debug.print("bundled {s} meta invalid: {s}\n", .{ entry.name, msg });
                return error.TestUnexpectedResult;
            },
        }
        var res = try zon_workflow.parse_and_compile(gpa, entry.source, entry.name);
        defer res.deinit(gpa);
        switch (res) {
            .ok => |lua_code| {
                var parser: LuaParser = undefined;
                parser.init(gpa);
                defer parser.deinit();
                try testing.expect(try parser.parse(lua_code, .{ .chunk = "=bundled" }));
            },
            .invalid => |msg| {
                std.debug.print("bundled {s} compile invalid: {s}\n", .{ entry.name, msg });
                return error.TestUnexpectedResult;
            },
        }
    }
}
