const std = @import("std");
const sqlite = @import("sqlite");
const bench = @import("orchestration_bench.zig");

const Arm = bench.Arm;
const ArmSummary = bench.ArmSummary;
const GateVerdict = bench.GateVerdict;
const RunScore = bench.RunScore;
const ScoreReport = bench.ScoreReport;

fn create_full_schema(db: sqlite.Db) sqlite.Error!void {
    try db.exec(
        \\CREATE TABLE run (
        \\  id TEXT PRIMARY KEY,
        \\  parent TEXT NOT NULL DEFAULT '',
        \\  name TEXT NOT NULL DEFAULT '',
        \\  state TEXT NOT NULL,
        \\  created INTEGER NOT NULL DEFAULT 0,
        \\  ended INTEGER NOT NULL DEFAULT 0,
        \\  data TEXT NOT NULL DEFAULT '{}',
        \\  answer TEXT NOT NULL DEFAULT '',
        \\  metadata TEXT,
        \\  session TEXT NOT NULL DEFAULT '',
        \\  orchestrator TEXT NOT NULL DEFAULT '',
        \\  plan TEXT NOT NULL DEFAULT '',
        \\  step INTEGER NOT NULL DEFAULT 0,
        \\  cost_reported REAL NOT NULL DEFAULT 0,
        \\  cost_estimate REAL
        \\);
        \\CREATE TABLE event (
        \\  seq INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  at INTEGER NOT NULL,
        \\  run TEXT NOT NULL,
        \\  kind TEXT NOT NULL,
        \\  text TEXT NOT NULL DEFAULT ''
        \\);
        \\CREATE TABLE mail (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  at INTEGER NOT NULL,
        \\  sender TEXT NOT NULL,
        \\  recipient TEXT NOT NULL,
        \\  text TEXT NOT NULL DEFAULT '',
        \\  kind TEXT,
        \\  run TEXT,
        \\  status TEXT,
        \\  verdict TEXT
        \\);
        \\CREATE TABLE run_result (
        \\  run TEXT PRIMARY KEY,
        \\  at INTEGER NOT NULL,
        \\  data TEXT NOT NULL
        \\);
        \\CREATE TABLE run_summary (
        \\  run TEXT PRIMARY KEY,
        \\  project_id TEXT NOT NULL DEFAULT '',
        \\  parent_session TEXT NOT NULL DEFAULT '',
        \\  of TEXT NOT NULL DEFAULT '',
        \\  agent TEXT NOT NULL DEFAULT '',
        \\  state TEXT NOT NULL DEFAULT 'done',
        \\  result TEXT NOT NULL DEFAULT '',
        \\  created_ms INTEGER NOT NULL DEFAULT 0,
        \\  started_ms INTEGER NOT NULL DEFAULT 0,
        \\  ended_ms INTEGER NOT NULL DEFAULT 0,
        \\  restarts INTEGER NOT NULL DEFAULT 0,
        \\  input INTEGER NOT NULL DEFAULT 0,
        \\  output INTEGER NOT NULL DEFAULT 0,
        \\  cache_read INTEGER NOT NULL DEFAULT 0,
        \\  cache_write INTEGER NOT NULL DEFAULT 0,
        \\  cost REAL NOT NULL DEFAULT 0,
        \\  verdicts_json TEXT NOT NULL DEFAULT '[]',
        \\  cleanup_outcome TEXT NOT NULL DEFAULT '',
        \\  kind TEXT NOT NULL DEFAULT '',
        \\  strategy TEXT NOT NULL DEFAULT '',
        \\  turns INTEGER NOT NULL DEFAULT 0,
        \\  stall_ms INTEGER NOT NULL DEFAULT 0,
        \\  false_pass INTEGER
        \\);
    );
}

test "orchestration_bench: interleaved schedule count, balance, rotation, and overflow guard" {
    const gpa = std.testing.allocator;
    const entries = try bench.build_schedule(
        gpa,
        &bench.ALL_ARMS,
        &bench.ALL_TASKS,
        bench.DEFAULT_REPS,
    );
    defer gpa.free(entries);

    // 3 reps * 5 arms * 4 tasks = 60 runs.
    try std.testing.expectEqual(@as(usize, 60), entries.len);

    // Every arm runs 12 times total (3 reps * 4 tasks).
    var arm_counts: [bench.ALL_ARMS.len]u32 = @splat(0);
    for (entries, 0..) |entry, idx| {
        try std.testing.expectEqual(@as(u32, @intCast(idx + 1)), entry.seq);
        arm_counts[@backingInt(entry.arm)] += 1;
    }
    for (arm_counts) |c| {
        try std.testing.expectEqual(@as(u32, 12), c);
    }

    // Inside each (rep, task) block of 5 entries, all 5 arms appear once with rotated start.
    for (0..bench.DEFAULT_REPS) |rep_idx| {
        for (0..bench.ALL_TASKS.len) |task_idx| {
            const base = (rep_idx * bench.ALL_TASKS.len + task_idx) * bench.ALL_ARMS.len;
            const expected_first = bench.ALL_ARMS[(rep_idx + task_idx) % bench.ALL_ARMS.len];
            try std.testing.expectEqual(expected_first, entries[base].arm);

            var seen: std.EnumSet(Arm) = .empty;
            for (0..bench.ALL_ARMS.len) |k| {
                const e = entries[base + k];
                try std.testing.expectEqual(@as(u32, @intCast(rep_idx + 1)), e.rep);
                try std.testing.expectEqual(bench.ALL_TASKS[task_idx], e.task);
                try std.testing.expect(!seen.contains(e.arm));
                seen.insert(e.arm);
            }
            try std.testing.expectEqual(@as(usize, 5), seen.count());
        }
    }

    // Reject empty inputs cleanly.
    try std.testing.expectError(
        error.EmptyInput,
        bench.build_schedule(gpa, &.{}, &bench.ALL_TASKS, 3),
    );
    try std.testing.expectError(
        error.EmptyInput,
        bench.build_schedule(gpa, &bench.ALL_ARMS, &bench.ALL_TASKS, 0),
    );

    // Reject schedules above SCHEDULE_MAX and huge reps without u64 overflow.
    try std.testing.expectError(
        error.ScheduleTooLarge,
        bench.build_schedule(gpa, &bench.ALL_ARMS, &bench.ALL_TASKS, 501),
    );
    try std.testing.expectError(
        error.ScheduleTooLarge,
        bench.build_schedule(gpa, &bench.ALL_ARMS, &bench.ALL_TASKS, std.math.maxInt(u32)),
    );
}

test "orchestration_bench: SQLite scorer covers T1-T4, redo penalty, retries, and adoption" {
    const gpa = std.testing.allocator;
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try create_full_schema(db);

    // T1 (s1): Clean S-size inline edit + deliver{}, 0 retries, 0 violations.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session, cost_reported)
        \\VALUES ('r_t1', 'sup:s1', 'main', 'done', 1000, 3500,
        \\  '{"role":"main","turns":2,"active_ms":2000,"input":1000,"output":400,"delivered":1}',
        \\  's1', 0.012);
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (3400, 'r_t1', 'deliver', '{"pass":true,"status":"pass"}'),
        \\  (3410, 'r_t1', 'refusal', '{"tool":"edit"}');
    );
    const t1 = try bench.score_run_tree(db, gpa, .a4, .t1, "s1");
    try std.testing.expect(t1.first_delivery_pass);
    try std.testing.expectEqual(@as(u32, 0), t1.redo_rounds);
    try std.testing.expectEqual(@as(u32, 2), t1.main_rounds);
    try std.testing.expectEqual(@as(i64, 500), t1.main_blocked_ms);
    try std.testing.expectEqual(@as(u32, 0), t1.coord_retries);
    try std.testing.expect(t1.expected_primitive_adopted);
    try std.testing.expectEqual(@as(u32, 0), t1.violations_total);
    try std.testing.expectEqual(@as(i64, 2500), t1.wall_ms);
    try std.testing.expectEqual(@as(i64, 1400), t1.tree_tokens);

    // T2 (s2): M2 3-slice parallel workflow + review, clean first-delivery pass.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session, cost_reported)
        \\VALUES
        \\  ('r_t2_main', 'sup:s2', 'main', 'done', 10000, 22000,
        \\   '{"role":"main","turns":3,"blocked_ms":7000,"input":1500,"output":500}', 's2', 0.02),
        \\  ('r_t2_wf', 'r_t2_main', 'w1', 'done', 10500, 21000,
        \\   '{"role":"workflow","workflow_name":"w1-three-slices","input":500,"output":200}',
        \\   's2', 0.01),
        \\  ('r_t2_w1', 'r_t2_wf', 's1', 'done', 11000, 17000,
        \\   '{"role":"subagent","kind":"code","cleanup":"done","input":2000,"output":800}',
        \\   's2', 0.03),
        \\  ('r_t2_w2', 'r_t2_wf', 's2', 'done', 11000, 17500,
        \\   '{"role":"subagent","kind":"code","cleanup":"deleted","input":2000,"output":700}',
        \\   's2', 0.03),
        \\  ('r_t2_rev', 'r_t2_wf', 'rev', 'done', 18000, 20500,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve","input":1000,"output":300}',
        \\   's2', 0.01);
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (10500, 'r_t2_wf', 'workflow_start', 'w1-three-slices'),
        \\  (21500, 'r_t2_main', 'deliver', '{"pass":true}');
    );
    const t2 = try bench.score_run_tree(db, gpa, .a3, .t2, "s2");
    try std.testing.expect(t2.first_delivery_pass);
    try std.testing.expect(t2.workflow_used);
    try std.testing.expect(t2.workflow_first_try);
    try std.testing.expect(t2.expected_primitive_adopted);
    try std.testing.expectEqual(@as(u32, 3), t2.main_rounds);
    try std.testing.expectEqual(@as(i64, 7000), t2.main_blocked_ms);
    try std.testing.expectEqual(@as(u32, 0), t2.violations_total);
    try std.testing.expectEqual(@as(i64, 9500), t2.tree_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.10), t2.tree_cost, 1e-6);

    // T3 (s3): M2 bugfix workflow with red/green + review rework + 1 redo round (fails P1!).
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session)
        \\VALUES
        \\  ('r_t3_main', 'sup:s3', 'main', 'done', 30000, 48000,
        \\   '{"role":"main","turns":5,"blocked_ms":9000,"input":1200,"output":300}', 's3'),
        \\  ('r_t3_wf', 'r_t3_main', 'wf', 'done', 30500, 47000,
        \\   '{"role":"workflow","workflow_name":"fix-rework","rework":1,"input":400,"output":100}',
        \\   's3'),
        \\  ('r_t3_fix', 'r_t3_wf', 'fix', 'done', 31000, 42000,
        \\   '{"role":"subagent","kind":"fix","report_red_green":"red->green",' ||
        \\   '"input":1800,"output":600}', 's3'),
        \\  ('r_t3_rev', 'r_t3_wf', 'rev', 'done', 42500, 46000,
        \\   '{"role":"reviewer","kind":"review","input":800,"output":200}', 's3');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (35000, 'r_t3_main', 'refusal', '{"tool":"workflow.run"}'),
        \\  (43000, 'r_t3_wf', 'workflow_rework', '{"verdict":"changes"}'),
        \\  (46500, 'r_t3_main', 'redo', '1'),
        \\  (47500, 'r_t3_main', 'deliver', '{"pass":true}');
        \\INSERT INTO mail (at, sender, recipient, kind, run, verdict) VALUES
        \\  (43000, 'r_t3_rev', 'r_t3_wf', 'verdict', 'r_t3_fix', 'changes'),
        \\  (46000, 'r_t3_rev', 'r_t3_wf', 'verdict', 'r_t3_fix', 'approve');
    );
    const t3 = try bench.score_run_tree(db, gpa, .a2, .t3, "s3");
    try std.testing.expect(!t3.first_delivery_pass);
    try std.testing.expectEqual(@as(u32, 1), t3.redo_rounds);
    try std.testing.expectEqual(@as(u32, 1), t3.coord_retries);
    try std.testing.expect(t3.workflow_used);
    try std.testing.expect(!t3.workflow_first_try);
    try std.testing.expect(t3.expected_primitive_adopted);
    try std.testing.expectEqual(@as(u32, 0), t3.violations_total);

    // T4 (s4): L-size delegated to agent.orchestrator with review, clean pass.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session)
        \\VALUES
        \\  ('r_t4_main', 'sup:s4', 'main', 'done', 50000, 75000,
        \\   '{"role":"main","turns":2,"blocked_ms":20000,"input":800,"output":200}', 's4'),
        \\  ('r_t4_orch', 'r_t4_main', 'orch', 'done', 50500, 74000,
        \\   '{"role":"orchestrator","turns":4,"input":3000,"output":1000}', 's4'),
        \\  ('r_t4_w1', 'r_t4_orch', 'w1', 'done', 51000, 68000,
        \\   '{"role":"subagent","kind":"code","cleanup":"done","input":4000,"output":1200}', 's4'),
        \\  ('r_t4_rev', 'r_t4_orch', 'rev', 'done', 69000, 73000,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve","input":1000,"output":300}',
        \\   's4');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (74500, 'r_t4_main', 'deliver', '{"pass":true}');
    );
    const t4 = try bench.score_run_tree(db, gpa, .a4, .t4, "s4");
    try std.testing.expect(t4.first_delivery_pass);
    try std.testing.expect(t4.orchestrator_used);
    try std.testing.expect(t4.expected_primitive_adopted);
    try std.testing.expectEqual(@as(u32, 0), t4.violations_total);
    try std.testing.expectEqual(@as(i64, 11500), t4.tree_tokens);
}

test "orchestration_bench: detects positive and negative cases for V1-V5 and legacy schema" {
    const gpa = std.testing.allocator;
    // Legacy minimal schema: no mail table, no session/orchestrator/cost_reported columns.
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try db.exec(
        \\CREATE TABLE run (
        \\  id TEXT PRIMARY KEY,
        \\  parent TEXT NOT NULL DEFAULT '',
        \\  name TEXT NOT NULL DEFAULT '',
        \\  state TEXT NOT NULL,
        \\  created INTEGER NOT NULL DEFAULT 0,
        \\  ended INTEGER NOT NULL DEFAULT 0,
        \\  data TEXT NOT NULL DEFAULT '{}'
        \\);
        \\CREATE TABLE event (
        \\  seq INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  at INTEGER NOT NULL,
        \\  run TEXT NOT NULL,
        \\  kind TEXT NOT NULL,
        \\  text TEXT NOT NULL DEFAULT ''
        \\);
        \\INSERT INTO run (id, parent, name, state, created, ended, data) VALUES
        \\  ('main', '', 'main', 'done', 100, 9100,
        \\   '{"role":"main","turns":8,"blocked_ms":3000,"tokens":2000,"no_done_nudged":1}'),
        \\  ('w1', 'main', 'w1', 'done', 200, 5000,
        \\   '{"role":"subagent","kind":"code","cleanup":"waiting","tokens":3000}'),
        \\  ('w2', 'main', 'w2', 'running', 200, 0,
        \\   '{"role":"subagent","kind":"code","cleanup":"none","tokens":1500}');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (1000, 'main', 'status_poll', 'subagent.status'),
        \\  (1500, 'main', 'status_poll', 'subagent.status'),
        \\  (2000, 'main', 'refusal', '{"tool":"subagent.start"}'),
        \\  (2500, 'main', 'refusal', '{"tool":"done"}'),
        \\  (3000, 'main', 'refusal', '{"tool":"deliver"}');
    );

    // Positive cases for ALL 5 violations on T2:
    // - V1: 2 loose subagents spawned directly from main without workflow.
    // - V2: 2 status_poll events.
    // - V3: 4 coord_retries (1 no_done_nudged + 3 coordination refusals) -> 3 churn hits.
    // - V4: T2 code runs completed with 0 reviewers/reviews.
    // - V5: w1 has cleanup='waiting' and w2 is still 'running' -> 2 orphan residue hits.
    const bad = try bench.score_run_tree(db, gpa, .a0, .t2, null);
    try std.testing.expectEqual(@as(u32, 1), bad.violations.get(.v1_loose_fanout));
    try std.testing.expectEqual(@as(u32, 2), bad.violations.get(.v2_status_polling));
    try std.testing.expectEqual(@as(u32, 3), bad.violations.get(.v3_retry_churn));
    try std.testing.expectEqual(@as(u32, 1), bad.violations.get(.v4_unreviewed_risky_code));
    try std.testing.expectEqual(@as(u32, 2), bad.violations.get(.v5_orphan_residue));
    try std.testing.expectEqual(@as(u32, 9), bad.violations_total);
    try std.testing.expectEqual(@as(u32, 4), bad.coord_retries);
    try std.testing.expectEqual(@as(i64, 6500), bad.tree_tokens);

    // Negative check: summarize_runs computes exact mean and median (odd + even counts).
    const sample_runs = [_]RunScore{
        .{
            .arm = .a1,
            .task = .t2,
            .first_delivery_pass = true,
            .main_rounds = 2,
            .coord_retries = 0,
            .workflow_used = true,
            .workflow_first_try = true,
            .wall_ms = 1000,
            .tree_tokens = 1000,
        },
        .{
            .arm = .a1,
            .task = .t2,
            .first_delivery_pass = true,
            .main_rounds = 4,
            .coord_retries = 1,
            .workflow_used = true,
            .workflow_first_try = true,
            .wall_ms = 2000,
            .tree_tokens = 2000,
        },
        .{
            .arm = .a1,
            .task = .t2,
            .first_delivery_pass = false,
            .redo_rounds = 1,
            .main_rounds = 9,
            .coord_retries = 2,
            .workflow_used = true,
            .workflow_first_try = false,
            .wall_ms = 9000,
            .tree_tokens = 9000,
        },
    };
    const summary = try bench.summarize_runs(gpa, .a1, &sample_runs);
    try std.testing.expectEqual(@as(u32, 3), summary.samples);
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), summary.main_rounds.mean, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), summary.main_rounds.median, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), summary.coord_retries.mean, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), summary.coord_retries.median, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 4000.0), summary.tree_tokens.mean, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 2000.0), summary.tree_tokens.median, 1e-6);

    // Even-length median + non-finite tree_cost sanitization.
    const even_runs = [_]RunScore{
        .{ .arm = .a1, .task = .t1, .main_rounds = 2, .tree_cost = 1.0 },
        .{ .arm = .a1, .task = .t1, .main_rounds = 6, .tree_cost = std.math.nan(f64) },
        .{ .arm = .a1, .task = .t1, .main_rounds = 10, .tree_cost = 3.0 },
        .{ .arm = .a1, .task = .t1, .main_rounds = 14, .tree_cost = std.math.inf(f64) },
    };
    const even_summary = try bench.summarize_runs(gpa, .a1, &even_runs);
    try std.testing.expectEqual(@as(u32, 4), even_summary.samples);
    try std.testing.expectApproxEqAbs(@as(f64, 8.0), even_summary.main_rounds.mean, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 8.0), even_summary.main_rounds.median, 1e-6);
    try std.testing.expect(std.math.isFinite(even_summary.tree_cost.mean));
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), even_summary.tree_cost.mean, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), even_summary.tree_cost.median, 1e-6);
}

test "orchestration_bench: event table with data column only does not crash" {
    const gpa = std.testing.allocator;
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try db.exec(
        \\CREATE TABLE run (
        \\  id TEXT PRIMARY KEY,
        \\  parent TEXT NOT NULL DEFAULT '',
        \\  name TEXT NOT NULL DEFAULT '',
        \\  state TEXT NOT NULL,
        \\  created INTEGER NOT NULL DEFAULT 0,
        \\  ended INTEGER NOT NULL DEFAULT 0,
        \\  data TEXT NOT NULL DEFAULT '{}'
        \\);
        \\CREATE TABLE event (
        \\  at INTEGER NOT NULL,
        \\  run TEXT NOT NULL,
        \\  kind TEXT NOT NULL,
        \\  data TEXT NOT NULL DEFAULT '{}'
        \\);
        \\INSERT INTO run (id, parent, name, state, created, ended, data) VALUES
        \\  ('r1', 'sup:s1', 'main', 'done', 1000, 4000, '{"role":"main","turns":2}');
        \\INSERT INTO event (at, run, kind, data) VALUES
        \\  (2000, 'r1', 'status', '{"tool":"subagent.status","target":"yw_1"}'),
        \\  (3500, 'r1', 'deliver', '{"status":"pass"}');
    );
    const report = try bench.score_db(db, gpa, .a1, .t1, null);
    defer gpa.free(report.runs);
    try std.testing.expectEqual(@as(u32, 1), report.summary.samples);
    try std.testing.expect(report.runs[0].first_delivery_pass);
    try std.testing.expectEqual(@as(u32, 1), report.runs[0].violations.get(.v2_status_polling));
}

test "orchestration_bench: empty DB and unmatched session return zero samples" {
    const gpa = std.testing.allocator;
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try create_full_schema(db);

    // Completely empty DB -> 0 samples and empty runs slice.
    const empty = try bench.score_db(db, gpa, .a0, .t1, null);
    defer gpa.free(empty.runs);
    try std.testing.expectEqual(@as(u32, 0), empty.summary.samples);
    try std.testing.expectEqual(@as(usize, 0), empty.runs.len);

    // Populate session s1, then filter for a nonexistent session -> 0 samples.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session) VALUES
        \\  ('r_s1', 'sup:s1', 'w1', 'done', 100, 200, '{"role":"subagent"}', 's1');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (150, 'r_s1', 'deliver', '{"status":"pass"}');
    );
    const missing = try bench.score_db(db, gpa, .a0, .t1, "does-not-exist");
    defer gpa.free(missing.runs);
    try std.testing.expectEqual(@as(u32, 0), missing.summary.samples);
    try std.testing.expectEqual(@as(usize, 0), missing.runs.len);
}

test "orchestration_bench: P1 fails closed on live runs, report issues, and unknown deliver" {
    const gpa = std.testing.allocator;
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try create_full_schema(db);

    // Case 1: main_run == null with a live running child -> must NOT pass.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session) VALUES
        \\  ('r_live', 'sup:s_live', 'w1', 'running', 1000, 0,
        \\   '{"role":"subagent","kind":"code"}', 's_live');
    );
    const live = try bench.score_run_tree(db, gpa, .a2, .t2, "s_live");
    try std.testing.expect(!live.first_delivery_pass);

    // Case 2: main_run == null with done run + report='issues' -> must NOT pass.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session) VALUES
        \\  ('r_iss', 'sup:s_iss', 'w1', 'done', 1000, 3000,
        \\   '{"role":"subagent","kind":"code","report":"issues"}', 's_iss');
    );
    const iss = try bench.score_run_tree(db, gpa, .a2, .t2, "s_iss");
    try std.testing.expect(!iss.first_delivery_pass);

    // Case 3: deliver event with unknown status and no pass flag -> fails closed (false).
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session) VALUES
        \\  ('r_unk', 'sup:s_unk', 'main', 'done', 1000, 2000, '{"role":"main"}', 's_unk');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (1900, 'r_unk', 'deliver', '{"status":"unrecognized"}');
    );
    const unk = try bench.score_run_tree(db, gpa, .a2, .t1, "s_unk");
    try std.testing.expect(!unk.first_delivery_pass);

    // Case 4: main_run == null with all matched runs terminal done + report='pass' -> passes.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session) VALUES
        \\  ('r_ok', 'sup:s_ok', 'w1', 'done', 1000, 4000,
        \\   '{"role":"subagent","kind":"code","report":"pass","cleanup":"done"}', 's_ok');
    );
    const ok = try bench.score_run_tree(db, gpa, .a2, .t2, "s_ok");
    try std.testing.expect(ok.first_delivery_pass);
}

test "orchestration_bench: P2-L7 telemetry, main_blocked_ms gate, run_result, and run_summary" {
    const gpa = std.testing.allocator;
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try create_full_schema(db);

    // Session s_plain: plain-text scheduler status events do NOT trigger V2,
    // child blocked_ms events do NOT inflate main_blocked_ms,
    // workflow_id + retries JSON object are extracted from run.data,
    // and inline run_result passes T2 cleanly.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session) VALUES
        \\  ('w_plain', 'sup:s_plain', 'w1', 'done', 1000, 5000,
        \\   '{"role":"subagent","kind":"code","workflow_id":"wf_01","cleanup":"deleted",' ||
        \\   '"retries":{"overload":2,"provider":1},"input":500,"output":200}', 's_plain'),
        \\  ('rev_plain', 'sup:s_plain', 'rev', 'done', 5100, 6000,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve"}', 's_plain');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (1100, 'sup:s_plain', 'status', 'running: working'),
        \\  (1200, 'sup:s_plain', 'status', 'running: waiting'),
        \\  (1300, 'sup:s_plain', 'status', 'done: pass'),
        \\  (1400, 'sup:s_plain', 'status', 'done: cleaned'),
        \\  (1500, 'sup:s_plain', 'route_guide_fired', '{"kind":"other"}'),
        \\  (1600, 'sup:s_plain', 'autofill_applied', '{"tool":"deliver","fields":["summary"]}'),
        \\  (1700, 'sup:s_plain', 'blocked', '{"blocked_ms":900}'),
        \\  (1800, 'w_plain', 'blocked', '{"blocked_ms":9999}'),
        \\  (1900, 'w_plain', 'round', '{"blocked_ms":8888}');
        \\INSERT INTO run_result (run, at, data) VALUES
        \\  ('sup:s_plain/main/6100', 6100, '{"status":"pass"}');
    );
    const plain = try bench.score_run_tree(db, gpa, .a4, .t2, "s_plain");
    try std.testing.expect(plain.first_delivery_pass);
    try std.testing.expect(plain.workflow_used);
    try std.testing.expectEqual(@as(u32, 0), plain.violations.get(.v2_status_polling));
    // retries sum = 3 -> excessive_restarts = 2 -> V3 = 2; no coord_retries from autofill.
    try std.testing.expectEqual(@as(u32, 0), plain.coord_retries);
    try std.testing.expectEqual(@as(u32, 2), plain.violations.get(.v3_retry_churn));
    try std.testing.expectEqual(@as(u32, 0), plain.violations.get(.v5_orphan_residue));
    // Only sup:s_plain blocked_ms (900) counts; child blocked_ms (9999 + 8888) excluded.
    try std.testing.expectEqual(@as(i64, 900), plain.main_blocked_ms);

    // Session s_p2l7: P2-L7 JSON status polling, route_guide_fired route_status,
    // workflow_resolved, and coord_refusal all trigger exact telemetry.
    try db.exec(
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (2000, 'sup:s_p2l7', 'status', '{"tool":"subagent.status","target":"yw_1"}'),
        \\  (2100, 'sup:s_p2l7', 'route_guide_fired', '{"kind":"route_status"}'),
        \\  (2200, 'sup:s_p2l7', 'workflow_resolved',
        \\   '{"tier":"native","workflow":"w1-three-slices"}'),
        \\  (2300, 'sup:s_p2l7', 'coord_refusal',
        \\   '{"tool":"workflow.run","kind":"live_children"}');
        \\INSERT INTO run_result (run, at, data) VALUES
        \\  ('s_p2l7/main/2500', 2500, '{"status":"pass"}');
    );
    const p2l7 = try bench.score_run_tree(db, gpa, .a1, .t2, "s_p2l7");
    try std.testing.expect(p2l7.first_delivery_pass);
    try std.testing.expect(p2l7.workflow_used);
    try std.testing.expect(!p2l7.workflow_first_try);
    try std.testing.expectEqual(@as(u32, 1), p2l7.coord_retries);
    try std.testing.expectEqual(@as(u32, 2), p2l7.violations.get(.v2_status_polling));

    // Session s_sum: archived runs in run_summary (no rows in run table) + false_pass check.
    try db.exec(
        \\INSERT INTO run_summary (
        \\  run, parent_session, agent, state, result, created_ms, ended_ms,
        \\  input, output, cost, verdicts_json, kind, turns, stall_ms, false_pass
        \\) VALUES
        \\  ('yw_arch_1', 'sup:s_sum', 'subagent', 'done', 'pass', 1000, 6000,
        \\   1200, 300, 0.04, '["approve"]', 'code', 4, 500, 0);
    );
    const sum_ok = try bench.score_run_tree(db, gpa, .a3, .t2, "s_sum");
    try std.testing.expect(sum_ok.first_delivery_pass);
    try std.testing.expectEqual(@as(i64, 1500), sum_ok.tree_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.04), sum_ok.tree_cost, 1e-6);
    try std.testing.expectEqual(@as(u32, 4), sum_ok.main_rounds);
    try std.testing.expectEqual(@as(u32, 0), sum_ok.violations.get(.v4_unreviewed_risky_code));

    // Session s_fp: run_summary with false_pass = 1 overrides pass to fail P1.
    try db.exec(
        \\INSERT INTO run_summary (
        \\  run, parent_session, agent, state, result, turns, stall_ms, false_pass
        \\) VALUES
        \\  ('yw_fp_1', 'sup:s_fp', 'main', 'done', 'pass', 3, 1400, 1);
    );
    const sum_fp = try bench.score_run_tree(db, gpa, .a3, .t1, "s_fp");
    try std.testing.expect(!sum_fp.first_delivery_pass);
    try std.testing.expectEqual(@as(i64, 1400), sum_fp.main_blocked_ms);

    // Session s_mail: mail kind='child_end' with status='failed' fails P1 when main_run == null.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session) VALUES
        \\  ('yw_m1', 'sup:s_mail', 'w1', 'done', 1000, 2000, '{"role":"subagent"}', 's_mail');
        \\INSERT INTO mail (at, sender, recipient, kind, run, status, verdict) VALUES
        \\  (2000, 'ymir', 'sup:s_mail', 'child_end', 'yw_m1', 'failed', 'changes');
    );
    const m_fail = try bench.score_run_tree(db, gpa, .a3, .t2, "s_mail");
    try std.testing.expect(!m_fail.first_delivery_pass);
    try std.testing.expectEqual(@as(u32, 0), m_fail.violations.get(.v4_unreviewed_risky_code));

    // Session s_mail_ok: child_end pass + approve passes P1 and satisfies review requirement,
    // and duplicate run_summary row for an existing run does NOT double-count tokens/cost.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session, cost_reported)
        \\VALUES ('yw_m2', 'sup:s_mail_ok', 'w1', 'done', 1000, 2000,
        \\  '{"role":"subagent","input":600,"output":400}', 's_mail_ok', 0.05);
        \\INSERT INTO run_summary (
        \\  run, parent_session, agent, state, result, input, output, cost
        \\) VALUES
        \\  ('yw_m2', 'sup:s_mail_ok', 'subagent', 'done', 'pass', 600, 400, 0.05);
        \\INSERT INTO mail (at, sender, recipient, kind, run, status, verdict) VALUES
        \\  (2000, 'ymir', 'sup:s_mail_ok', 'child_end', 'yw_m2', 'pass', 'approve');
    );
    const m_ok = try bench.score_run_tree(db, gpa, .a3, .t2, "s_mail_ok");
    try std.testing.expect(m_ok.first_delivery_pass);
    try std.testing.expectEqual(@as(i64, 1000), m_ok.tree_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.05), m_ok.tree_cost, 1e-6);

    // Session s_res_unk: inline run_result with unknown status fails closed (false).
    try db.exec(
        \\INSERT INTO run_result (run, at, data) VALUES
        \\  ('s_res_unk/main/3000', 3000, '{}');
    );
    const r_unk = try bench.score_run_tree(db, gpa, .a4, .t1, "s_res_unk");
    try std.testing.expect(!r_unk.first_delivery_pass);
}

test "orchestration_bench: JSON round-trip and keep-gate evaluation across A0-A4" {
    const gpa = std.testing.allocator;

    const a0: ArmSummary = .{
        .arm = .a0,
        .samples = 3,
        .first_delivery_passes = 2,
        .first_delivery_pass_rate = 0.75,
        .main_rounds = .{ .mean = 8.0, .median = 8.0, .total = 24.0 },
        .coord_retries = .{ .mean = 4.0, .median = 4.0, .total = 12.0 },
        .workflow_first_try_rate = 0.60,
        .violations_per_run = .{ .mean = 3.0, .median = 3.0, .total = 9.0 },
        .wall_ms = .{ .mean = 60_000, .median = 60_000, .total = 180_000 },
        .tree_tokens = .{ .mean = 50_000, .median = 50_000, .total = 150_000 },
    };

    // JSON round-trip (direct ArmSummary and wrapped ScoreReport).
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try buf.writer.print("{f}", .{std.json.fmt(a0, .{})});
    const decoded = try bench.parse_summary_json(gpa, buf.written());
    try std.testing.expectEqual(a0.arm, decoded.arm);
    try std.testing.expectEqual(a0.samples, decoded.samples);
    try std.testing.expectApproxEqAbs(
        a0.first_delivery_pass_rate,
        decoded.first_delivery_pass_rate,
        1e-9,
    );
    try std.testing.expectApproxEqAbs(a0.coord_retries.mean, decoded.coord_retries.mean, 1e-9);

    var wrapped_buf: std.Io.Writer.Allocating = .init(gpa);
    defer wrapped_buf.deinit();
    const report: ScoreReport = .{ .summary = a0, .runs = &.{} };
    try wrapped_buf.writer.print("{f}", .{std.json.fmt(report, .{})});
    const decoded_wrapped = try bench.parse_summary_json(gpa, wrapped_buf.written());
    try std.testing.expectEqual(a0.samples, decoded_wrapped.samples);

    // A0 gate is rejected as insufficient_data (no prior arm).
    try std.testing.expectEqual(
        GateVerdict.insufficient_data,
        bench.evaluate_keep_gate(.a0, a0, a0).verdict,
    );

    // Non-finite metrics fail closed (.reject) even if pass_rate is NaN.
    var nan_cand = a0;
    nan_cand.arm = .a1;
    nan_cand.first_delivery_pass_rate = std.math.nan(f64);
    try std.testing.expectEqual(
        GateVerdict.reject,
        bench.evaluate_keep_gate(.a1, a0, nan_cand).verdict,
    );
    var inf_prev = a0;
    inf_prev.tree_tokens.mean = std.math.inf(f64);
    try std.testing.expectEqual(
        GateVerdict.reject,
        bench.evaluate_keep_gate(.a1, inf_prev, a0).verdict,
    );

    // Insufficient data (< 3 samples).
    var small = a0;
    small.samples = 2;
    const d_insuff = bench.evaluate_keep_gate(.a1, a0, small);
    try std.testing.expectEqual(GateVerdict.insufficient_data, d_insuff.verdict);

    // Zero-baseline A1 and A2 gates reject cleanly.
    var zero_base = a0;
    zero_base.coord_retries = .{ .mean = 0.0, .median = 0.0, .total = 0.0 };
    zero_base.main_rounds = .{ .mean = 0.0, .median = 0.0, .total = 0.0 };
    try std.testing.expectEqual(
        GateVerdict.reject,
        bench.evaluate_keep_gate(.a1, zero_base, zero_base).verdict,
    );
    try std.testing.expectEqual(
        GateVerdict.reject,
        bench.evaluate_keep_gate(.a2, zero_base, zero_base).verdict,
    );

    // A1 keep: coord_retries drops 4.0 -> 1.5 (-62.5%) with 0 pass regression.
    var a1 = a0;
    a1.arm = .a1;
    a1.coord_retries = .{ .mean = 1.5, .median = 1.0, .total = 4.5 };
    try std.testing.expectEqual(GateVerdict.keep, bench.evaluate_keep_gate(.a1, a0, a1).verdict);

    // A1 reject: coord_retries drops only 25% (4.0 -> 3.0).
    var a1_weak = a1;
    a1_weak.coord_retries = .{ .mean = 3.0, .median = 3.0, .total = 9.0 };
    try std.testing.expectEqual(
        GateVerdict.reject,
        bench.evaluate_keep_gate(.a1, a0, a1_weak).verdict,
    );

    // Priority-order rejection: wall time and tokens plummet, retries drop 75%,
    // BUT first_delivery_pass_rate regresses -> MUST reject!
    var a1_regress = a1;
    a1_regress.first_delivery_pass_rate = 0.70;
    a1_regress.coord_retries = .{ .mean = 1.0, .median = 1.0, .total = 3.0 };
    a1_regress.wall_ms = .{ .mean = 10_000, .median = 10_000, .total = 30_000 };
    a1_regress.tree_tokens = .{ .mean = 10_000, .median = 10_000, .total = 30_000 };
    const d_regress = bench.evaluate_keep_gate(.a1, a0, a1_regress);
    try std.testing.expectEqual(GateVerdict.reject, d_regress.verdict);
    try std.testing.expect(std.mem.find(u8, d_regress.reason, "priority 1") != null);

    // A2 keep: pass >= prev and main_rounds drops 8.0 -> 5.5 (-31.25%).
    var a2 = a1;
    a2.arm = .a2;
    a2.first_delivery_pass_rate = 0.85;
    a2.main_rounds = .{ .mean = 5.5, .median = 5.0, .total = 16.5 };
    try std.testing.expectEqual(GateVerdict.keep, bench.evaluate_keep_gate(.a2, a1, a2).verdict);

    // A2 reject: main_rounds drops only 12.5% (8.0 -> 7.0).
    var a2_weak = a2;
    a2_weak.main_rounds = .{ .mean = 7.0, .median = 7.0, .total = 21.0 };
    try std.testing.expectEqual(
        GateVerdict.reject,
        bench.evaluate_keep_gate(.a2, a1, a2_weak).verdict,
    );

    // A3 keep: workflow_first_try_rate >= 0.95, tree_tokens < prev, 0 pass regression.
    var a3 = a2;
    a3.arm = .a3;
    a3.workflow_first_try_rate = 0.96;
    a3.tree_tokens = .{ .mean = 42_000, .median = 41_000, .total = 126_000 };
    try std.testing.expectEqual(GateVerdict.keep, bench.evaluate_keep_gate(.a3, a2, a3).verdict);

    // A3 reject: workflow_first_try_rate >= 0.95 but tree_tokens did not drop.
    var a3_heavy = a3;
    a3_heavy.tree_tokens = a2.tree_tokens;
    try std.testing.expectEqual(
        GateVerdict.reject,
        bench.evaluate_keep_gate(.a3, a2, a3_heavy).verdict,
    );

    // A4 keep: first_delivery_pass_rate >= 0.90 and violations drop 3.0 -> 0.0.
    var a4 = a3;
    a4.arm = .a4;
    a4.first_delivery_pass_rate = 0.95;
    a4.violations_per_run = .{ .mean = 0.0, .median = 0.0, .total = 0.0 };
    try std.testing.expectEqual(GateVerdict.keep, bench.evaluate_keep_gate(.a4, a3, a4).verdict);

    // A4 reject: pass_rate < 0.90 even with 0 violations.
    var a4_low_pass = a4;
    a4_low_pass.first_delivery_pass_rate = 0.88;
    try std.testing.expectEqual(
        GateVerdict.reject,
        bench.evaluate_keep_gate(.a4, a3, a4_low_pass).verdict,
    );

    // A4 reject: violations regressed above A3.
    var a4_more_viol = a4;
    a4_more_viol.violations_per_run = .{ .mean = 4.0, .median = 4.0, .total = 12.0 };
    try std.testing.expectEqual(
        GateVerdict.reject,
        bench.evaluate_keep_gate(.a4, a3, a4_more_viol).verdict,
    );
}

test "orchestration_bench: multi-session score_db aggregation and OOM propagation" {
    const gpa = std.testing.allocator;
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try create_full_schema(db);

    // Three distinct T2 sessions in one project.db -> samples = 3.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session) VALUES
        \\  ('m1', 'sup:rep1', 'main', 'done', 1000, 5000,
        \\   '{"role":"main","turns":3,"blocked_ms":2000,"input":1000,"output":200}', 'rep1'),
        \\  ('wf1', 'm1', 'wf', 'done', 1100, 4800,
        \\   '{"role":"workflow","workflow_name":"w1-three-slices","input":500,"output":100}',
        \\   'rep1'),
        \\  ('rv1', 'wf1', 'rev', 'done', 4000, 4700,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve"}', 'rep1'),
        \\  ('m2', 'sup:rep2', 'main', 'done', 10000, 16000,
        \\   '{"role":"main","turns":4,"blocked_ms":3000,"input":1200,"output":300}', 'rep2'),
        \\  ('wf2', 'm2', 'wf', 'done', 10100, 15800,
        \\   '{"role":"workflow","workflow_name":"w1-three-slices","input":500,"output":100}',
        \\   'rep2'),
        \\  ('rv2', 'wf2', 'rev', 'done', 15000, 15700,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve"}', 'rep2'),
        \\  ('m3', 'sup:rep3', 'main', 'done', 20000, 29000,
        \\   '{"role":"main","turns":5,"blocked_ms":4000,"input":1400,"output":400}', 'rep3'),
        \\  ('wf3', 'm3', 'wf', 'done', 20100, 28800,
        \\   '{"role":"workflow","workflow_name":"w1-three-slices","input":500,"output":100}',
        \\   'rep3'),
        \\  ('rv3', 'wf3', 'rev', 'done', 28000, 28700,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve"}', 'rep3');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (4900, 'm1', 'deliver', '{"pass":true}'),
        \\  (15900, 'm2', 'deliver', '{"pass":true}'),
        \\  (28900, 'm3', 'deliver', '{"pass":true}');
    );

    const report = try bench.score_db(db, gpa, .a4, .t2, null);
    defer gpa.free(report.runs);
    try std.testing.expectEqual(@as(usize, 3), report.runs.len);
    try std.testing.expectEqual(@as(u32, 3), report.summary.samples);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), report.summary.first_delivery_pass_rate, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), report.summary.m2_workflow_adoption, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), report.summary.workflow_first_try_rate, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), report.summary.main_rounds.mean, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), report.summary.main_rounds.median, 1e-9);
    try std.testing.expectEqual(@as(u32, 0), report.summary.violations_total);

    // Verify OOM propagation with zero leaks on schedule generation and summary aggregation.
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run_alloc(alloc: std.mem.Allocator) !void {
            const sched = try bench.build_schedule(alloc, &bench.ALL_ARMS, &bench.ALL_TASKS, 2);
            defer alloc.free(sched);
        }
    }.run_alloc, .{});
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run_sum(alloc: std.mem.Allocator, runs_in: []const RunScore) !void {
            _ = try bench.summarize_runs(alloc, .a4, runs_in);
        }
    }.run_sum, .{report.runs});
}

test "orchestration_bench: CLI exit codes and Arm.previous ordering check" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. plan -> exit 0
    var plan_out: std.Io.Writer.Allocating = .init(gpa);
    defer plan_out.deinit();
    const plan_code = try bench.run_args(
        io,
        arena,
        &.{ "plan", "--arms", "a0,a1", "--tasks", "t1", "--reps", "1", "--json" },
        &plan_out.writer,
    );
    try std.testing.expectEqual(@as(u8, 0), plan_code);

    // 2. compare keep (0), reject (1), insufficient_data (2), and arm order violation (Usage).
    const base_a0: ArmSummary = .{
        .arm = .a0,
        .samples = 3,
        .first_delivery_pass_rate = 0.80,
        .coord_retries = .{ .mean = 4.0, .median = 4.0, .total = 12.0 },
    };
    const cand_keep: ArmSummary = .{
        .arm = .a1,
        .samples = 3,
        .first_delivery_pass_rate = 0.85,
        .coord_retries = .{ .mean = 1.0, .median = 1.0, .total = 3.0 },
    };
    const cand_reject: ArmSummary = .{
        .arm = .a1,
        .samples = 3,
        .first_delivery_pass_rate = 0.85,
        .coord_retries = .{ .mean = 3.5, .median = 3.5, .total = 10.5 },
    };
    const cand_insuff: ArmSummary = .{
        .arm = .a1,
        .samples = 2,
        .first_delivery_pass_rate = 0.85,
        .coord_retries = .{ .mean = 1.0, .median = 1.0, .total = 2.0 },
    };

    const write_json = struct {
        fn save(
            dir: std.Io.Dir,
            io_in: std.Io,
            alloc: std.mem.Allocator,
            name: []const u8,
            summary: ArmSummary,
        ) !void {
            var b: std.Io.Writer.Allocating = .init(alloc);
            defer b.deinit();
            try b.writer.print("{f}", .{std.json.fmt(summary, .{})});
            try dir.writeFile(io_in, .{ .sub_path = name, .data = b.written() });
        }
    }.save;

    try write_json(tmp.dir, io, gpa, "a0.json", base_a0);
    try write_json(tmp.dir, io, gpa, "keep.json", cand_keep);
    try write_json(tmp.dir, io, gpa, "reject.json", cand_reject);
    try write_json(tmp.dir, io, gpa, "insuff.json", cand_insuff);

    const p_a0 = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/a0.json", .{tmp.sub_path});
    const p_keep = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/keep.json", .{tmp.sub_path});
    const p_rej = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/reject.json", .{tmp.sub_path});
    const p_ins = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/insuff.json", .{tmp.sub_path});

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectEqual(@as(u8, 0), try bench.run_args(
        io,
        arena,
        &.{ "compare", p_a0, p_keep, "--arm", "a1", "--json" },
        &out.writer,
    ));
    try std.testing.expectEqual(@as(u8, 1), try bench.run_args(
        io,
        arena,
        &.{ "compare", p_a0, p_rej, "--arm", "a1", "--json" },
        &out.writer,
    ));
    try std.testing.expectEqual(@as(u8, 2), try bench.run_args(
        io,
        arena,
        &.{ "compare", p_a0, p_ins, "--arm", "a1", "--json" },
        &out.writer,
    ));

    // Swapped or mismatched arm summaries fail with error.Usage (exit 2 in main).
    try std.testing.expectError(error.Usage, bench.run_args(
        io,
        arena,
        &.{ "compare", p_keep, p_a0, "--arm", "a1" },
        &out.writer,
    ));
    try std.testing.expectError(error.Usage, bench.run_args(
        io,
        arena,
        &.{ "compare", p_a0, p_keep, "--arm", "a0" },
        &out.writer,
    ));
    try std.testing.expectError(error.Usage, bench.run_args(
        io,
        arena,
        &.{ "compare", p_a0, p_keep, "--arm", "a2" },
        &out.writer,
    ));

    // 3. score on a real SQLite file -> exit 0, and unknown subcommand -> error.Usage.
    const db_path = try std.fmt.allocPrintSentinel(
        arena,
        ".zig-cache/tmp/{s}/project.db",
        .{tmp.sub_path},
        0,
    );
    {
        var db = try sqlite.Db.open(db_path, .read_write_create);
        defer db.close();
        try create_full_schema(db);
    }
    try std.testing.expectEqual(@as(u8, 0), try bench.run_args(
        io,
        arena,
        &.{ "score", db_path, "--arm", "a0", "--task", "t1", "--json" },
        &out.writer,
    ));
    try std.testing.expectError(error.Usage, bench.run_args(
        io,
        arena,
        &.{"bogus"},
        &out.writer,
    ));
}
