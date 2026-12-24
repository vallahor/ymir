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
    .{ .name = "adversarial", .source = ADVERSARIAL_ZON },
    .{ .name = "debate", .source = DEBATE_ZON },
    .{ .name = "design", .source = DESIGN_ZON },
    .{ .name = "docs", .source = DOCS_ZON },
    .{ .name = "fanout", .source = FANOUT_ZON },
    .{ .name = "investigate", .source = INVESTIGATE_ZON },
    .{ .name = "issue_factory", .source = ISSUE_FACTORY_ZON },
    .{ .name = "judge", .source = JUDGE_ZON },
    .{ .name = "lane", .source = LANE_ZON },
    .{ .name = "pipeline", .source = PIPELINE_ZON },
    .{ .name = "race", .source = RACE_ZON },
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
    \\        .{ .name = "accept", .description = "Optional list of acceptance checks" },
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
    \\        .{ .name = "accept", .description = "Optional list of acceptance checks" },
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
const JUDGE_ZON =
    \\.{
    \\    .name = "judge",
    \\    .description = "Implement, check, and score via independent LLM-as-a-Judge with rework",
    \\    .when = "High-assurance feature or fix needing strict independent scoring before merge",
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Scoped brief and acceptance criteria",
    \\           .required = true },
    \\    },
    \\    .max_revisions = 2,
    \\    .entry = "implement",
    \\    .stages = .{
    \\        .{
    \\            .id = "implement",
    \\            .kind = .agent,
    \\            .role = .code,
    \\            .worktree = true,
    \\            .task = "Implement cleanly: {task}\n\nJudge feedback:\n{feedback}",
    \\            .on_ok = "verify",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "verify",
    \\            .kind = .check,
    \\            .of = "implement",
    \\            .on_ok = "score",
    \\            .on_fail = "implement",
    \\        },
    \\        .{
    \\            .id = "score",
    \\            .kind = .agent,
    \\            .role = .eval,
    \\            .of = "implement",
    \\            .effort = .high,
    \\            .instructions =
    \\                \\Act as a strict scorer. Derive at least one independent check directly
    \\                \\from the user task before reading the diff. Reject stubs or weak tests.
    \\            ,
    \\            .task = "Score implementation against all acceptance criteria for: {task}",
    \\            .on_ok = "done",
    \\            .on_fail = "implement",
    \\        },
    \\    },
    \\}
;

const ADVERSARIAL_ZON =
    \\.{
    \\    .name = "adversarial",
    \\    .description = "Red-Team / Blue-Team: build or take existing work, attack, patch, judge",
    \\    .when = "Security-sensitive, concurrent, parser, or high-risk changes needing hardening",
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Scope to implement and red-team",
    \\           .required = true },
    \\        .{ .name = "existing",
    \\           .description = "Commit, branch or run id to attack; skips the build" },
    \\    },
    \\    .max_revisions = 2,
    \\    .entry = "start",
    \\    .stages = .{
    \\        .{
    \\            .id = "start",
    \\            .kind = .script,
    \\            .before =
    \\                \\local work = args.existing
    \\                \\if not work then return end
    \\                \\if work:find("^yw_%x+$") then ctx.runs.build = work end
    \\                \\ctx.task = ctx.task .. "\n\nExisting work: " .. work ..
    \\                \\  ". Attack and fix this work; do not build it again. " ..
    \\                \\  "If your worktree does not contain it, merge it there first."
    \\            ,
    \\            .script = "return true",
    \\            .next = "args.existing and 'red_team' or 'build'",
    \\            .on_ok = "build",
    \\        },
    \\        .{
    \\            .id = "build",
    \\            .kind = .agent,
    \\            .role = .code,
    \\            .worktree = true,
    \\            .task = "Build with strict bounds: {task}\n\nPrevious feedback:\n{feedback}",
    \\            .on_ok = "red_team",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "red_team",
    \\            .kind = .agent,
    \\            .role = .review,
    \\            .of = "build",
    \\            .effort = .high,
    \\            .instructions =
    \\                \\RED TEAM: Actively try to break the implementation. Hunt injection,
    \\                \\overflows, races, lost wakeups, leaks, symlink escapes, and silent
    \\                \\fallbacks. Report concrete exploit/repro scenarios with path:line.
    \\            ,
    \\            .task = "Red-team audit and attempt to break implementation for: {task}",
    \\            .next = "(ok and args.existing) and 'done' or ''",
    \\            .on_ok = "verify",
    \\            .on_fail = "blue_team",
    \\        },
    \\        .{
    \\            .id = "blue_team",
    \\            .kind = .agent,
    \\            .role = .fix,
    \\            .of = "build",
    \\            .worktree = true,
    \\            .instructions =
    \\                \\BLUE TEAM: Write failing regression tests for each valid finding first,
    \\                \\then patch all root causes cleanly.
    \\            ,
    \\            .task = "Patch red-team findings for: {task}\n\nFindings:\n{stage.red_team}",
    \\            .next = "ctx.runs.build = ctx.runs.build or ctx.runs.blue_team",
    \\            .on_ok = "verify",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "verify",
    \\            .kind = .check,
    \\            .on_ok = "judge",
    \\            .on_fail = "blue_team",
    \\        },
    \\        .{
    \\            .id = "judge",
    \\            .kind = .agent,
    \\            .role = .eval,
    \\            .of = "build",
    \\            .effort = .high,
    \\            .task = "Verify every red-team finding is fixed with tests for: {task}",
    \\            .on_ok = "done",
    \\            .on_fail = "blue_team",
    \\        },
    \\    },
    \\}
;

const DEBATE_ZON =
    \\.{
    \\    .name = "debate",
    \\    .description = "Parallel actor debate (proposer/critic/simplifier) -> judge + gate",
    \\    .when = "Architectural trade-offs or RFCs where parallel viewpoints improve decisions",
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Architectural problem to debate",
    \\           .required = true },
    \\    },
    \\    .max_revisions = 1,
    \\    .entry = "perspectives",
    \\    .stages = .{
    \\        .{
    \\            .id = "perspectives",
    \\            .kind = .parallel,
    \\            .policy = .all_ok,
    \\            .branches = .{
    \\                .{
    \\                    .id = "proposer",
    \\                    .role = .design,
    \\                    .instructions =
    \\                        \\Argue for the strongest architecture with layout and invariants.
    \\                    ,
    \\                    .task = "Propose the best full design for: {task}",
    \\                },
    \\                .{
    \\                    .id = "critic",
    \\                    .role = .investigate,
    \\                    .instructions =
    \\                        \\Play devil's advocate: expose failure modes and complexity.
    \\                    ,
    \\                    .task = "Critically stress-test risks and failure modes for: {task}",
    \\                },
    \\                .{
    \\                    .id = "simplifier",
    \\                    .role = .investigate,
    \\                    .instructions =
    \\                        \\Argue for the smallest surgical change solving 95% cleanly.
    \\                    ,
    \\                    .task = "Find the minimal surgical alternative for: {task}",
    \\                },
    \\            },
    \\            .on_ok = "synthesize",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "synthesize",
    \\            .kind = .agent,
    \\            .role = .design,
    \\            .effort = .high,
    \\            .instructions =
    \\                \\Act as impartial judge. Weigh all three arguments, adopt or reject each
    \\                \\trade-off with reasons, and output one concrete implementation plan.
    \\            ,
    \\            .task = "Synthesize debate for: {task}\n\nArguments:\n{stage.perspectives}",
    \\            .on_ok = "approve",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "approve",
    \\            .kind = .gate,
    \\            .question = "Approve synthesized decision?\n\n{stage.synthesize}",
    \\            .options = .{ "approve", "revise", "abort" },
    \\            .approve = "approve",
    \\            .on_ok = "done",
    \\            .on_fail = "block",
    \\        },
    \\    },
    \\}
;

const RACE_ZON =
    \\.{
    \\    .name = "race",
    \\    .description = "Speculative BEAM race: 2 approaches in parallel, cancel loser, review",
    \\    .when = "Uncertain fixes where racing two strategies reduces latency and risk",
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Problem to solve via parallel speculative race",
    \\           .required = true },
    \\    },
    \\    .max_revisions = 1,
    \\    .entry = "contest",
    \\    .stages = .{
    \\        .{
    \\            .id = "contest",
    \\            .kind = .parallel,
    \\            .policy = .any_ok,
    \\            .cancel_losers = true,
    \\            .branches = .{
    \\                .{
    \\                    .id = "minimal",
    \\                    .role = .code,
    \\                    .worktree = true,
    \\                    .instructions =
    \\                        \\Strategy A: take the smallest localized surgical change.
    \\                    ,
    \\                    .task = "Solve with minimal localized change: {task}",
    \\                },
    \\                .{
    \\                    .id = "structural",
    \\                    .role = .code,
    \\                    .worktree = true,
    \\                    .instructions =
    \\                        \\Strategy B: solve cleanly at the root abstraction/type level.
    \\                    ,
    \\                    .task = "Solve at root abstraction level: {task}",
    \\                },
    \\            },
    \\            .on_ok = "verify",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "verify",
    \\            .kind = .check,
    \\            .on_ok = "review",
    \\            .on_fail = "block",
    \\        },
    \\        .{
    \\            .id = "review",
    \\            .kind = .agent,
    \\            .role = .review,
    \\            .of = "contest",
    \\            .task = "Review race winner for: {task}\n\nWinner:\n{stage.contest}",
    \\            .on_ok = "done",
    \\            .on_fail = "block",
    \\        },
    \\    },
    \\}
;

const PIPELINE_ZON =
    \\.{
    \\    .name = "pipeline",
    \\    .description = "Composable pipeline: run workflows sequentially, forwarding outputs",
    \\    .when = "Composing multiple workflows sequentially (e.g. multiple /workflow: chips)",
    \\    .inputs = .{
    \\        .{ .name = "task", .description = "Overall task goal across pipeline stages",
    \\           .required = true },
    \\        .{ .name = "workflows", .description = "Ordered workflow names to run",
    \\           .required = true, .example = "{\"lane\", \"review\"}" },
    \\    },
    \\    .max_revisions = 0,
    \\    .entry = "run_chain",
    \\    .stages = .{
    \\        .{
    \\            .id = "run_chain",
    \\            .kind = .script,
    \\            .script =
    \\                \\local list = args.workflows
    \\                \\if type(list) == "string" then
    \\                \\  local parsed = {}
    \\                \\  for w in list:gmatch("[^,%s]+") do parsed[#parsed + 1] = w end
    \\                \\  list = parsed
    \\                \\end
    \\                \\if type(list) ~= "table" or #list == 0 then
    \\                \\  return { ok = false, error = "pipeline: workflows must be non-empty" }
    \\                \\end
    \\                \\local prev_out = ""
    \\                \\local stage_runs = {}
    \\                \\local steps = {}
    \\                \\for i = 1, #list do
    \\                \\  local wf_name = list[i]
    \\                \\  local step_task = args.task or ""
    \\                \\  if prev_out ~= "" then
    \\                \\    local prev_name = list[i - 1]
    \\                \\    local hdr = "\n\nPrevious (" .. prev_name .. "):\n"
    \\                \\    step_task = step_task .. hdr .. prev_out
    \\                \\  end
    \\                \\  local defaults = { task = step_task, _inherited = true }
    \\                \\  local wf_args = _nested("run_chain", defaults)
    \\                \\  local s = workflow.start{ name = wf_name, args = wf_args }
    \\                \\  stage_runs[wf_name] = s.run
    \\                \\  ctx.runs[wf_name] = s.run
    \\                \\  ctx.runs[i .. "_" .. wf_name] = s.run
    \\                \\  steps[#steps + 1] = { workflow = wf_name, run = s.run }
    \\                \\  local w = wait{ runs = { s.run } }
    \\                \\  local r = (w and w.runs and w.runs[1]) or {}
    \\                \\  local txt = _run_text(r)
    \\                \\  if not _run_ok(r, "workflow") then
    \\                \\    local err = "pipeline stage " .. wf_name .. " failed: " .. txt
    \\                \\    ctx.outputs.steps = json.encode(steps)
    \\                \\    return { ok = false, error = err, runs = stage_runs, steps = steps }
    \\                \\  end
    \\                \\  prev_out = txt
    \\                \\end
    \\                \\ctx.outputs.steps = json.encode(steps)
    \\                \\return { ok = true, summary = prev_out, runs = stage_runs, steps = steps }
    \\            ,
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
