//! Standalone test root. Import the observation adapter from an export of eaf1910 as
//! `baseline`; the local adapter sees only the candidate. No command text goes to a process.
//!
//! In a private scratch directory export `git archive eaf1910 server/src` and put a copy of
//! policy_portability_observe.zig in that export's server/src. With OLD set to the export:
//!   zig test -j1 -fllvm --test-filter 'policy portability:' --dep baseline --dep state_paths \
//!     -Mroot=server/src/policy_portability_test.zig \
//!     -Mbaseline=$OLD/server/src/policy_portability_observe.zig \
//!     -Mstate_paths=shared/state_paths.zig
//! To run the original named assertions, test the observation adapter in each tree with
//! --test-filter 'bash parse:' --test-filter 'inline code:' --test-filter 'resolve:'.
const std = @import("std");
const baseline = @import("baseline");
const candidate = @import("policy_portability_observe.zig");
const Case = struct {
    input: []const u8,
    required: enum { reader, data, retain_lock, loosen } = .reader,
    // Some graph readers did not lock at eaf1910. They must pass both current policy checks.
    graph_reader: bool = false,
};

fn retained(comptime header: []const u8) Case {
    return .{ .input = header ++ "\nMARK\nE", .required = .retain_lock, .graph_reader = true };
}

// The four allowances are specific to these rows. grep takes a pattern, the separate
// version query has no input edge, the upstream shell feeds cat (not vice versa), and
// printf treats the shell name as data. None reads the here-doc as a script.
const cases = [_]Case{
    .{ .input = "cat <<E | b\\ash\nMARK\nE" },
    .{ .input = "cat <<E | cat | b''ash\nMARK\nE" },
    .{ .input = "( b\\ash ) <<E\nMARK\nE" },
    .{ .input = "{ b''ash; } <<E\nMARK\nE" },
    .{ .input = "cat <<E | { ( b''ash ); }\nMARK\nE" },
    .{ .input = "b\\ash <<<'MARK'" },
    .{ .input = "b''ash <(cat <<E\nMARK\nE\n)" },
    .{ .input = "exec b\\ash <<E\nMARK\nE" },
    .{ .input = "cat <<E | bash -s -- arg\nMARK\nE" },
    .{ .input = "cat <<E | bash --\nMARK\nE" },
    .{ .input = "! { b''ash; } <<E\nMARK\nE" },
    .{ .input = "cat <<E | grep x\nMARK\nE", .required = .data },
    .{ .input = "cat <<E | grep bash\nMARK\nE", .required = .retain_lock },
    .{ .input = "cat <<E; bash -V\nMARK\nE", .required = .loosen },
    .{ .input = "bash | cat <<E\nMARK\nE", .required = .loosen },
    .{ .input = "{ cat; } <<E\nMARK\nE", .required = .data },
    .{ .input = "cat <<<'MARK'", .required = .data },
    .{ .input = "cat <(cat <<E\nMARK\nE\n)", .required = .data },
    .{ .input = "printf %s bash <<E\nMARK\nE", .required = .loosen },
    .{ .input = "grep bash <<E\nMARK\nE", .required = .loosen },
    .{ .input = "cat > \"$(pwd)/notes.md\" <<'EOF'\nMARK\nEOF", .required = .data },
    .{ .input = "cat > \"$(bash -c x)\" <<E\nMARK\nE" },
    .{ .input = "eval \"$(cat)\" <<E\nMARK\nE" },
    retained("cat <<E >\"$($X)\""),
    retained("cat <<E >\"$($SHELL)\""),
    retained("cat <<E >\"$(\"$X\")\""),
    retained("cat <<E >\"$(command \"$X\")\""),
    retained("cat <<E >\"$(b$()ash)\""),
    retained("cat <<E >\"$(b${X}ash)\""),
    retained("cat <<E >\"$(. /dev/./stdin)\""),
    retained("cat <<E >\"$(bash /dev/fd/../stdin)\""),
    retained("cat <<E >\"$(. ./link)\""),
    retained("f() { bash; }\ncat <<E >\"$(f)\""),
    retained("{ echo \"$($X)\"; } <<E"),
    retained("pwd() { :; }\ncat <<E >\"$(command pwd)\""),
    retained("cat <<E >\"$(</dev/./stdin)\""),
    .{ .input = "cat <<E >\"$(date +%F)\"\nMARK\nE", .required = .data },
    .{ .input = "cat <<E >\"$(git rev-parse --show-toplevel)\"\nMARK\nE", .required = .data },
    .{ .input = "cat <<E >\"$(command env pwd)\"\nMARK\nE", .required = .data },
    .{ .input = "cat <<E >\"$(<notes.md)\"\nMARK\nE", .required = .data },
    .{ .input = "if bash; then :; fi <<E\nMARK\nE", .required = .retain_lock },
    .{ .input = "while bash; do :; done <<E\nMARK\nE", .required = .retain_lock },
    .{ .input = "for x in a; do bash; done <<E\nMARK\nE", .required = .retain_lock },
    .{ .input = "case x in x) bash;; esac <<E\nMARK\nE", .required = .retain_lock },
    .{ .input = "f() { bash; }; f <<E\nMARK\nE", .required = .retain_lock },
    .{ .input = "/fixture/bash <<E\nMARK\nE", .required = .retain_lock },
    .{ .input = "source /dev/stdin <<E\nMARK\nE", .required = .retain_lock },
    .{ .input = "eval marker <<E\nMARK\nE", .required = .retain_lock },
    .{ .input = "cat <<E\n$(MARK)\nE", .required = .retain_lock },
    .{ .input = "cat <<E\n`MARK`\nE", .required = .retain_lock },
    .{ .input = "exec <<E; bash\nMARK\nE", .required = .retain_lock },
    .{ .input = "exec 3<<E; bash <&3\nMARK\nE", .required = .retain_lock },
    .{ .input = "eval eval eval eval MARK" },
    .{ .input = "bash /dev/stdin <<E\nMARK\nE" },
    .{ .input = "sh /dev/fd/0 <<E\nMARK\nE" },
    .{ .input = ". /dev/stdin <<E\nMARK\nE" },
    .{ .input = "eval \"$(cat <<E\nMARK\nE\n)\"" },
    .{ .input = "$(cat <<E\nMARK\nE\n)" },
    .{ .input = "exec <<E\nMARK\nE\nbash" },
    .{ .input = "exec 3<<E\nMARK\nE\nbash <&3" },
    .{ .input = "until bash; do :; done <<E\nMARK\nE" },
    .{ .input = "select x in a; do bash; done <<E\nMARK\nE" },
    .{ .input = "printf '%s' 'until' <<E\nMARK\nE", .required = .data },
    .{ .input = "printf '%s' 'select' <<E\nMARK\nE", .required = .data },
};

test "policy portability: retain parser decisions" {
    var failures: usize = 0;
    for (cases, 1..) |case, row| {
        var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        const before, const after = std.mem.cut(u8, case.input, "MARK").?;
        // NUL operands are parser bytes, not valid process arguments.
        const inline_input = try std.mem.concat(arena, u8, &.{ before, "python3 -c \x00", after });
        const lock_input = try std.mem.concat(arena, u8, &.{ before, "sudo \x00", after });
        const old_inline = try baseline.inline_denied(arena, inline_input);
        const new_inline = try candidate.inline_denied(arena, inline_input);
        const old_lock = try baseline.lock(arena, lock_input);
        const new_lock = try candidate.lock(arena, lock_input);
        const ok = switch (case.required) {
            .reader => new_inline and new_lock != .none,
            .data => !old_inline and old_lock == .none and !new_inline and new_lock == .none,
            .loosen => old_lock == .sudo and !new_inline and new_lock == .none,
            .retain_lock => new_lock != .none and if (case.graph_reader)
                new_inline
            else
                old_lock != .none and (!old_inline or new_inline),
        };
        std.debug.print("row {d}: inline {} -> {}, lock {t} -> {t}, pass={}\n", .{
            row, old_inline, new_inline, old_lock, new_lock, ok,
        });
        if (!ok) failures += 1;
    }
    try std.testing.expectEqual(0, failures);
}

// TSV quotes backslashes, newlines and tabs; shell quotes are literal bytes.
fn input_bytes(arena: std.mem.Allocator, cell: []const u8) ![]const u8 {
    var bytes: std.ArrayList(u8) = try .initCapacity(arena, cell.len);
    var i: usize = 0;
    while (i < cell.len) : (i += 1) {
        var c = cell[i];
        if (c == '\\') {
            i += 1;
            if (i == cell.len) return error.BadLedgerEscape;
            c = switch (cell[i]) {
                'n' => '\n',
                't' => '\t',
                '\\' => '\\',
                else => return error.BadLedgerEscape,
            };
        }
        bytes.appendAssumeCapacity(c);
    }
    return bytes.items;
}

test "policy portability: named ledger decisions" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    for ([_][]const u8{ "repo/.git", "repo/tests", "outer/inner/.git" }) |dir|
        try fixture.dir.createDirPath(io, dir);
    try fixture.dir.writeFile(io, .{ .sub_path = "repo/setup.py", .data = "" });
    try fixture.dir.writeFile(io, .{ .sub_path = "outer/package.json", .data = "{}" });
    const file = "docs/parity/ledger_policy.tsv";
    const ledger = try std.Io.Dir.cwd().readFileAlloc(io, file, gpa, .limited(1 << 20));
    defer gpa.free(ledger);
    var lines = std.mem.tokenizeAny(u8, ledger, "\r\n");
    var counts: [5]usize = @splat(0);
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        _ = fields.next(); // area
        const id = fields.next() orelse return error.BadLedgerRow;
        const prefix = "agent_core/test_inline_code_";
        if (!std.mem.startsWith(u8, id, prefix)) continue;
        const suite, _ = std.mem.cutScalar(u8, id[prefix.len..], '/') orelse continue;
        const Suite = enum { scripts, heredoc_script, python, walk, project_language };
        const kind = std.meta.stringToEnum(Suite, suite) orelse continue;
        const index: usize = @backingInt(kind);
        counts[index] += 1;
        var storage: std.heap.ArenaAllocator = .init(gpa);
        defer storage.deinit();
        const arena = storage.allocator();
        var input = try input_bytes(arena, fields.next() orelse return error.BadLedgerRow);
        const assertion = fields.next() orelse return error.BadLedgerRow;
        var cwd: []const u8 = ".";
        if (kind == .project_language) {
            const command, const folder = std.mem.cut(u8, input, " (cwd ") orelse
                return error.BadLedgerRow;
            if (folder.len == 0 or folder[folder.len - 1] != ')') return error.BadLedgerRow;
            cwd = try fixture.dir.realPathFileAlloc(io, folder[0 .. folder.len - 1], arena);
            input = command;
        }
        const refused = std.mem.startsWith(u8, assertion, "refused");
        if (!refused and !std.mem.startsWith(u8, assertion, "allowed") and
            !std.mem.startsWith(u8, assertion, "scope limit:")) return error.UnknownLedgerAssertion;
        const previous = try baseline.refusal(arena, cwd, input);
        const current = try candidate.refusal(arena, cwd, input);
        const previous_lock = try baseline.lock(arena, input);
        const current_lock = try candidate.lock(arena, input);
        const exception = std.mem.eql(u8, id, "agent_core/test_inline_code_python/2.25");
        const policy_prefix = "Blocked by the agent productivity policy: ";
        const text_ok = if (current) |reason| std.mem.startsWith(u8, reason, policy_prefix) and
            (kind != .heredoc_script or std.mem.find(u8, reason, "edit_files{glob=") != null) and
            std.mem.find(u8, reason, "Nothing in this command ran") != null else true;
        const ok = (previous != null) == refused and (current != null) == refused and text_ok and
            std.mem.eql(u8, previous orelse "", current orelse "") and
            (previous_lock == .none or current_lock != .none or exception);
        if (!ok) std.debug.print("ledger mismatch: {s}; refused {} -> {}, lock {t} -> {t}\n", .{
            id, previous != null, current != null, previous_lock, current_lock,
        });
        try std.testing.expect(ok);
    }
    try std.testing.expectEqualSlices(usize, &.{ 41, 7, 67, 68, 7 }, &counts);
    std.debug.print("ledger: scripts {d}, here-doc {d}, Python {d}, walk {d}, project {d}\n", .{
        counts[0], counts[1], counts[2], counts[3], counts[4],
    });
}

test "policy portability: depth five locks" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    // A parser lock is not required to diagnose sudo. Its generated action must reach
    // the actual floor, even in full mode.
    try std.testing.expect(try baseline.lock(storage.allocator(), "sudo \x00") == .sudo);
    try std.testing.expect(try candidate.lock(storage.allocator(), "sudo \x00") == .sudo);
    const input = "eval eval eval eval eval marker\x00";
    try std.testing.expect(try baseline.lock(storage.allocator(), input) == .parser);
    try std.testing.expect(try candidate.lock(storage.allocator(), input) == .parser);
    var doc: []const u8 = "marker\x00";
    for (0..5) |i| doc = try storage.allocator().print("bash <<'E{d}'\n{s}\nE{d}", .{ i, doc, i });
    try std.testing.expect(try baseline.lock(storage.allocator(), doc) == .parser);
    try std.testing.expect(try candidate.lock(storage.allocator(), doc) == .parser);
}
