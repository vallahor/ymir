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

const Suite = enum { scripts, heredoc_script, python, walk, project_language };
const Verdict = enum { refused, allowed, scope_limit };
/// A named decision: the suite, its label, the verdict and the command. A project_language
/// command ends with " (cwd FOLDER)", a folder of the test fixture.
const Decision = struct { Suite, []const u8, Verdict, []const u8 };

const decisions = [_]Decision{
    .{ .scripts, "1.1", .refused, "ruby -e 'puts 1'" },
    .{ .scripts, "1.2", .refused, "ruby -rjson -e x" },
    .{ .scripts, "1.3", .refused, "ruby -r json -e x" },
    .{ .scripts, "1.4", .refused, "ruby3.3 -ne x f" },
    .{ .scripts, "1.5", .refused, "ruby" },
    .{ .scripts, "1.6", .refused, "ruby -" },
    .{ .scripts, "1.7", .refused, "cat f | ruby" },
    .{ .scripts, "1.8", .refused, "ruby -v -e x" },
    .{ .scripts, "1.9", .refused, "ruby <<'RB'\nputs 1\nRB" },
    .{ .scripts, "1.10", .refused, "bash -lc 'ruby -e x'" },
    .{ .scripts, "1.11", .refused, "echo \"$(ruby -e x)\"" },
    .{ .scripts, "1.12", .refused, "perl -e x" },
    .{ .scripts, "1.13", .refused, "perl -lne x f" },
    .{ .scripts, "1.14", .refused, "perl -E x" },
    .{ .scripts, "1.15", .refused, "perl -pi -e x f" },
    .{ .scripts, "1.16", .refused, "perl -I lib -e x" },
    .{ .scripts, "1.17", .refused, "perl5.36 -ane x" },
    .{ .scripts, "1.18", .refused, "perl < x.pl" },
    .{ .scripts, "1.19", .refused, "node -e x" },
    .{ .scripts, "1.20", .refused, "node -p x" },
    .{ .scripts, "1.21", .refused, "node --eval=x" },
    .{ .scripts, "1.22", .refused, "node --print x" },
    .{ .scripts, "1.23", .refused, "nodejs -r m -e x" },
    .{ .scripts, "1.24", .refused, "node" },
    .{ .scripts, "1.25", .refused, "node -" },
    .{ .scripts, "1.26", .refused, "env -i node -e x" },
    .{ .scripts, "2.1", .allowed, "ruby tools/x.rb -e y" },
    .{ .scripts, "2.2", .allowed, "ruby -v" },
    .{ .scripts, "2.3", .allowed, "ruby --version" },
    .{ .scripts, "2.4", .allowed, "ruby -c tools/x.rb" },
    .{ .scripts, "2.5", .allowed, "perl -v" },
    .{ .scripts, "2.6", .allowed, "perl -pie f" },
    .{ .scripts, "2.7", .allowed, "perl tools/x.pl -e y" },
    .{ .scripts, "2.8", .allowed, "node tools/x.mjs -e y" },
    .{ .scripts, "2.9", .allowed, "node -v" },
    .{ .scripts, "2.10", .allowed, "node --check x.js" },
    .{ .scripts, "2.11", .allowed, "node -- x.js" },
    .{ .scripts, "2.12", .allowed, "rubocop -e" },
    .{ .scripts, "2.13", .allowed, "nodemon -e js" },
    .{ .scripts, "2.14", .allowed, "grep -e ruby f" },
    .{ .scripts, "2.15", .allowed, "echo node -e x" },
    .{
        .heredoc_script,
        "1.1",
        .refused,
        "cat > \"$D/ren.pl\" <<'EOF'\nprint 1;\nEOF\nfor f in a b; do perl \"$D/ren.pl\" " ++
            "\"$f\" > \"$D/t\"; done",
    },
    .{
        .heredoc_script,
        "1.2",
        .refused,
        "cat <<'EOF' > /tmp/x.py\nprint(1)\nEOF\npython3 /tmp/x.py",
    },
    .{
        .heredoc_script,
        "1.3",
        .refused,
        "mkdir -p d && cat >d/x.rb <<EOF\nputs 1\nEOF\nruby -w d/x.rb",
    },
    .{
        .heredoc_script,
        "2.1",
        .allowed,
        "cat > in.txt <<'EOF'\ndata\nEOF\npython3 tools/x.py in.txt",
    },
    .{ .heredoc_script, "2.2", .allowed, "cat > x.pl <<'EOF'\nprint 1;\nEOF" },
    .{ .heredoc_script, "2.3", .allowed, "echo 1 > x.pl\nperl x.pl" },
    .{ .heredoc_script, "2.4", .allowed, "perl tools/ren.pl f" },
    .{ .python, "1.1", .refused, "python -c 'print(1)'" },
    .{ .python, "1.2", .refused, "python3 -cprint(1)" },
    .{ .python, "1.3", .refused, "python3.12 -Ic 'print(1)'" },
    .{ .python, "1.4", .refused, "'/usr/bin/python3' -uc 'print(1)'" },
    .{ .python, "1.5", .refused, "python -" },
    .{ .python, "1.6", .refused, "python -- -" },
    .{ .python, "1.7", .refused, "python" },
    .{ .python, "1.8", .refused, "python3 -I" },
    .{ .python, "1.9", .refused, "python3 <<'EOF'\nprint(1)\nEOF" },
    .{ .python, "1.10", .refused, "python3 - <<-EOF\n\tprint(1)\n\tEOF" },
    .{ .python, "1.11", .refused, "printf 'print(1)' | python3" },
    .{ .python, "1.12", .refused, "python3 /dev/stdin" },
    .{ .python, "1.13", .refused, "python3 /dev/fd/0" },
    .{ .python, "1.14", .refused, "python3 /proc/self/fd/0" },
    .{ .python, "1.15", .refused, "X=1 /usr/bin/env -i --unset NAME python3 -c x" },
    .{ .python, "1.16", .refused, "env -u NAME python3 -c x" },
    .{ .python, "1.17", .refused, "env --unset=NAME -- python3 -c x" },
    .{ .python, "1.18", .refused, "env -S 'python3 -c x'" },
    .{ .python, "1.19", .refused, "env --split-string 'python3 -c x'" },
    .{ .python, "1.20", .refused, "command -- python3 -c x" },
    .{ .python, "1.21", .refused, "exec python3 -c x" },
    .{ .python, "1.22", .refused, "nohup python3 -c x" },
    .{ .python, "1.23", .refused, "echo ok && python3 -c x" },
    .{ .python, "1.24", .refused, "(python3 -c x)" },
    .{ .python, "1.25", .refused, "echo ok\npython3 -c x" },
    .{ .python, "1.26", .refused, "echo ok; python3 -c x" },
    .{ .python, "1.27", .refused, "bash -lc 'python3 -c x'" },
    .{ .python, "1.28", .refused, "eval 'python3 -c x'" },
    .{ .python, "1.29", .refused, "echo \"$(python3 -c x)\"" },
    .{ .python, "1.30", .refused, "echo `python3 -c x`" },
    .{ .python, "1.31", .refused, "python3 -W ignore -X dev -c x" },
    .{ .python, "1.32", .refused, "python3 -Wignore -Xdev -c x" },
    .{ .python, "1.33", .refused, "echo ok > \"$(python3 -c x)\"" },
    .{ .python, "1.34", .refused, "python3 --unknown script.py" },
    .{ .python, "1.35", .refused, "python3 \"$SCRIPT\"" },
    .{ .python, "1.36", .refused, "printf '%s\\n' '<<EOF'\npython3 -c x\nEOF" },
    .{ .python, "2.1", .allowed, "python3 tools/project.py -c x" },
    .{ .python, "2.2", .allowed, "python3 'tools/project utility.py'" },
    .{ .python, "2.3", .allowed, "python3 -I -W ignore -X dev tools/x.py" },
    .{ .python, "2.4", .allowed, "python3 \"2\">out" },
    .{ .python, "2.5", .allowed, "python3 \\2>out" },
    .{ .python, "2.6", .allowed, "echo ok &> python3" },
    .{ .python, "2.7", .allowed, "echo ok &>> python3" },
    .{ .python, "2.8", .allowed, "python3 -- -c" },
    .{ .python, "2.9", .allowed, "python3 -m pytest -c config" },
    .{ .python, "2.10", .allowed, "python3 -Im build" },
    .{ .python, "2.11", .allowed, "pytest -c config" },
    .{ .python, "2.12", .allowed, "python3 -h -c x" },
    .{ .python, "2.13", .allowed, "python3 --version -c x" },
    .{ .python, "2.14", .allowed, "python3 -V" },
    .{ .python, "2.15", .allowed, "python3 --check-hash-based-pycs always tools/x.py" },
    .{ .python, "2.16", .allowed, "printf '%s' 'python3 -c x'" },
    .{ .python, "2.17", .allowed, "grep python3 notes.txt" },
    .{ .python, "2.18", .allowed, "echo python3" },
    .{ .python, "2.19", .allowed, "echo ok # $(python3 -c x)" },
    .{ .python, "2.20", .allowed, "echo \"\\$(python3 -c x)\"" },
    .{ .python, "2.21", .allowed, "echo '$(python3 -c x)'" },
    .{ .python, "2.22", .allowed, "sh script.sh -c 'python3 -c x'" },
    .{ .python, "2.23", .allowed, "cat <<$(python3 -c x)\nliteral body\n$(python3 -c x)" },
    .{ .python, "2.24", .allowed, "cat <<'EOF'\npython3 -c x\nEOF" },
    .{ .python, "2.25", .allowed, "printf '%s' bash <<'EOF'\npython3 -c x\nEOF" },
    .{ .python, "2.26", .allowed, "env -u NAME python3 script.py -c x" },
    .{ .python, "2.27", .allowed, "command python3 -m pytest" },
    .{ .python, "2.28", .allowed, "git status --short" },
    .{ .python, "2.29", .allowed, "odin check src" },
    .{ .python, "3.1", .scope_limit, "$PYTHON -c x" },
    .{ .python, "3.2", .scope_limit, "wrapper python3 -c x" },
    .{ .project_language, "1", .allowed, "python3 -c 'import django; print(1)' (cwd repo)" },
    .{
        .project_language,
        "2",
        .allowed,
        "cd tests && python runtests.py x; python -c \"import django\" (cwd repo/tests)",
    },
    .{ .project_language, "3", .refused, "perl -pi -e 's/a/b/' f (cwd repo)" },
    .{ .project_language, "4", .refused, "node -e x (cwd repo)" },
    .{ .project_language, "5", .allowed, "node -e x (cwd outer)" },
    .{ .project_language, "6", .refused, "node -e x (cwd outer/inner)" },
    .{ .project_language, "7", .refused, "lua -e x (cwd repo)" },
    .{ .walk, "1.1", .refused, "py\"thon\"3 -c x" },
    .{ .walk, "1.2", .refused, "pyth\\on3 -c x" },
    .{ .walk, "1.3", .refused, "'perl' -e x" },
    .{ .walk, "1.4", .refused, "pyth\\\non3 -c x" },
    .{ .walk, "1.5", .refused, "\"no\"de -e x" },
    .{ .walk, "1.6", .refused, "eval \"py\"\"thon3 -c x\"" },
    .{ .walk, "1.7", .refused, "bash <<EOF\npython3 -c x\nEOF" },
    .{ .walk, "1.8", .refused, "bash -s <<'EOF'\nruby -e x\nEOF" },
    .{ .walk, "1.9", .refused, "cat <<EOF\n$(python3 -c x)\nEOF" },
    .{ .walk, "1.10", .refused, "timeout 5 python3 -c x" },
    .{ .walk, "1.11", .refused, "if python3 -c x; then :; fi" },
    .{ .walk, "1.12", .refused, "{ node -e x; }" },
    .{ .walk, "1.13", .refused, "xargs -I{} python3 -c x" },
    .{ .walk, "1.14", .refused, "time perl -e x" },
    .{ .walk, "1.15", .refused, "bash -o pipefail -c 'python3 -c x'" },
    .{ .walk, "1.16", .refused, "env --split-string='python3 -c x'" },
    .{ .walk, "1.17", .refused, "env -Spython3 -c x" },
    .{ .walk, "1.18", .refused, "env -S 'python3' -c x" },
    .{ .walk, "1.19", .refused, "/opt/x/env FOO=1 python3 -c x" },
    .{ .walk, "1.20", .refused, "php -r 'echo 1;'" },
    .{ .walk, "1.21", .refused, "php -r'echo 1;'" },
    .{ .walk, "1.22", .refused, "php -B x -R y" },
    .{ .walk, "1.23", .refused, "php" },
    .{ .walk, "1.24", .refused, "echo x | php" },
    .{ .walk, "1.25", .refused, "php -- -" },
    .{ .walk, "1.26", .refused, "lua -e 'print(1)'" },
    .{ .walk, "1.27", .refused, "lua5.4 -eprint(1)" },
    .{ .walk, "1.28", .refused, "lua -" },
    .{ .walk, "1.29", .refused, "lua" },
    .{ .walk, "1.30", .refused, "lua -v -e x" },
    .{ .walk, "1.31", .refused, "lua -l m -e x" },
    .{ .walk, "1.32", .refused, "deno eval 'console.log(1)'" },
    .{ .walk, "1.33", .refused, "bun -e x" },
    .{ .walk, "1.34", .refused, "bun --eval=x" },
    .{ .walk, "1.35", .refused, "bun -p x" },
    .{ .walk, "1.36", .refused, "bun eval x" },
    .{ .walk, "1.37", .refused, "Rscript -e 1" },
    .{ .walk, "1.38", .refused, "Rscript --vanilla -e 1" },
    .{ .walk, "1.39", .refused, "Rscript -" },
    .{ .walk, "2.1", .allowed, "php tools/x.php -r y" },
    .{ .walk, "2.2", .allowed, "php --version" },
    .{ .walk, "2.3", .allowed, "php -v" },
    .{ .walk, "2.4", .allowed, "php -l x.php" },
    .{ .walk, "2.5", .allowed, "php -S localhost:8000" },
    .{ .walk, "2.6", .allowed, "php -d memory_limit=1G vendor/bin/phpunit" },
    .{ .walk, "2.7", .allowed, "php artisan migrate" },
    .{ .walk, "2.8", .allowed, "lua tools/x.lua -e y" },
    .{ .walk, "2.9", .allowed, "lua -v" },
    .{ .walk, "2.10", .allowed, "luacheck src" },
    .{ .walk, "2.11", .allowed, "deno run x.ts" },
    .{ .walk, "2.12", .allowed, "deno --version" },
    .{ .walk, "2.13", .allowed, "deno" },
    .{ .walk, "2.14", .allowed, "bun run build" },
    .{ .walk, "2.15", .allowed, "bun x.ts" },
    .{ .walk, "2.16", .allowed, "bun --version" },
    .{ .walk, "2.17", .allowed, "bun" },
    .{ .walk, "2.18", .allowed, "Rscript x.R -e y" },
    .{ .walk, "2.19", .allowed, "Rscript --version" },
    .{ .walk, "2.20", .allowed, "Rscript" },
    .{ .walk, "2.21", .allowed, "osascript -e 'display notification \"x\"'" },
    .{ .walk, "2.22", .allowed, "command -v python3" },
    .{ .walk, "2.23", .allowed, "command -V node" },
    .{ .walk, "2.24", .allowed, "cat <<'EOF'\n$(python3 -c x)\nEOF" },
    .{ .walk, "2.25", .allowed, "echo ok # `python3 -c x`" },
    .{ .walk, "2.26", .allowed, "sh -- script.sh -c 'python3 -c x'" },
    .{ .walk, "2.27", .allowed, "env -S 'echo' python3 -c x" },
    .{ .walk, "2.28", .allowed, "ls src | grep lua" },
    .{ .walk, "2.29", .allowed, "git log --grep=python" },
};

test "policy portability: named decisions" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    for ([_][]const u8{ "repo/.git", "repo/tests", "outer/inner/.git" }) |dir|
        try fixture.dir.createDirPath(io, dir);
    try fixture.dir.writeFile(io, .{ .sub_path = "repo/setup.py", .data = "" });
    try fixture.dir.writeFile(io, .{ .sub_path = "outer/package.json", .data = "{}" });
    var counts: [5]usize = @splat(0);
    for (decisions) |decision| {
        const kind, const label, const verdict, var input = decision;
        const index: usize = @backingInt(kind);
        counts[index] += 1;
        var storage: std.heap.ArenaAllocator = .init(gpa);
        defer storage.deinit();
        const arena = storage.allocator();
        var cwd: []const u8 = ".";
        if (kind == .project_language) {
            const command, const folder = std.mem.cut(u8, input, " (cwd ") orelse
                return error.BadDecision;
            if (folder.len == 0 or folder[folder.len - 1] != ')') return error.BadDecision;
            cwd = try fixture.dir.realPathFileAlloc(io, folder[0 .. folder.len - 1], arena);
            input = command;
        }
        const refused = verdict == .refused;
        const previous = try baseline.refusal(arena, cwd, input);
        const current = try candidate.refusal(arena, cwd, input);
        const previous_lock = try baseline.lock(arena, input);
        const current_lock = try candidate.lock(arena, input);
        const exception = kind == .python and std.mem.eql(u8, label, "2.25");
        const policy_prefix = "Blocked by the agent productivity policy: ";
        const text_ok = if (current) |reason| std.mem.startsWith(u8, reason, policy_prefix) and
            (kind != .heredoc_script or std.mem.find(u8, reason, "edit_files{glob=") != null) and
            std.mem.find(u8, reason, "Nothing in this command ran") != null else true;
        const ok = (previous != null) == refused and (current != null) == refused and text_ok and
            std.mem.eql(u8, previous orelse "", current orelse "") and
            (previous_lock == .none or current_lock != .none or exception);
        if (!ok) std.debug.print(
            "decision mismatch: {t}/{s}; refused {} -> {}, lock {t} -> {t}\n",
            .{ kind, label, previous != null, current != null, previous_lock, current_lock },
        );
        try std.testing.expect(ok);
    }
    try std.testing.expectEqualSlices(usize, &.{ 41, 7, 67, 68, 7 }, &counts);
    std.debug.print("decisions: scripts {d}, here-doc {d}, Python {d}, walk {d}, project {d}\n", .{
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
