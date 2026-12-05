# Rule cards (Zig 0.17.1)

Read a card when you write code that its rule covers, or when a review cites its id. The ids are
the rule ids of SKILL.md "Core rules". SKILL.md has the rule; the card adds the form that goes
wrong and how to find it.

Each card has the same parts in the same order, and a part with nothing to say is absent:

- The heading is the id and the rule as an imperative. `[ymir]` marks a rule of this project.
- **Wrong** and **Right** show one case in both forms. Both compile: the compiler does not find
  the wrong form, so the card must. The code is in `checks/rules.zig` under the same id
  (`zig test checks/rules.zig`).
- **Exception** is a closed list. A case that is not in it needs a decision of the user.
- **Why** is the fault that the rule prevents.
- **Check** is the command that finds a break in the added lines of a diff, or "review" when
  only a reader can find it.

The card form (imperative title, a marked pair of examples, a closed list of exceptions, the
reason last, a named tool where one exists) follows the Google Rust style guide,
<https://google.github.io/styleguide/rustguide.html> (CC-BY 3.0). The text and the code are ours.

## Find a break in a diff

A hit is a line to read, not a verdict: the comment says which hits are right. The commands are
in a code block, not a table, so that each `|` is the shell's.

```sh
D="git diff <base>...HEAD -- '*.zig'"
# H1: no hit is right (the leading + is 1 byte).
eval $D | grep '^+' | awk 'length > 101'
# D2, H3: right in a parameter or a local, wrong in a field.
eval $D | grep -nE '^\+.*: \??(\[\])?\*(const )?[A-Z]'
# D6, H4: right when the text is user content or an open set.
eval $D | grep -nE '^\+.*mem\.eql\(u8'
# S4, C12, H2: no hit is right in a new API.
eval $D | grep -nE '^\+.*(pub fn .*\) !|anyerror|: anytype)'
# S5, H2: right when a comment proves that no failure is left.
eval $D | grep -nE '^\+.*catch (\{\}|unreachable)'
# C2, H5: right when the body counts and fails at a named limit.
eval $D | grep -nE '^\+.*while \(true\)'
# C10: right in a parameter or a local, wrong in a stored field.
eval $D | grep -nE '^\+.*[a-z_]+: \??usize\b'
# T3: no hit is right in a fixture lookup.
eval $D | grep -nE '^\+.*(orelse unreachable|\.\?;)'
# T13, H7: wrong when a removed expectEqual came back as startsWith.
eval $D | grep -nE '^[-+].*(startsWith|endsWith|expectEqual)'
```

## Data layout

<a id="d2"></a>

### D2. Store a typed index, never a pointer

A field that refers to another object is a typed index or a generational handle. Resolve it
where you use it.

Wrong:

```zig
const WrongNode = struct { value: u32, parent: ?*WrongNode };
```

Right:

```zig
const NodeIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,
};
const Node = struct { value: u32, parent: NodeIndex };

fn parent_value(nodes: []const Node, index: NodeIndex) ?u32 {
    const parent = nodes[@backingInt(index)].parent;
    if (parent == .none) return null;
    return nodes[@backingInt(parent)].value;
}
```

Exception: a cached pointer into storage that never moves, on a measured hot path, with one
owner, one refresh function and an assert against the index (performance-memory.md section 3).

Why: an array that grows moves its items, and each pointer into it then names freed memory. The
index is half the size, it survives the growth, and its type stops a node index from being used
on another array.

Check: the D2 command. A pointer in a parameter or a local for one call is right (D4).

<a id="d5"></a>

### D5. Put variants in a `union(enum)`, not in a kind with optional fields

Each variant holds only its own fields, and each reader is an exhaustive `switch`.

Wrong:

```zig
const WrongJob = struct {
    kind: enum { queued, running, failed },
    pid: ?u32 = null,
    reason: ?[]const u8 = null,
};
const wrong: WrongJob = .{ .kind = .queued, .pid = 41, .reason = "exit 1" }; // compiles
```

Right:

```zig
const Job = union(enum) {
    queued,
    running: struct { pid: u32 },
    failed: struct { reason: []const u8 },

    fn pid(job: Job) ?u32 {
        return switch (job) {
            .running => |payload| payload.pid,
            .queued, .failed => null,
        };
    }
};
```

Why: the wrong form can hold a state that no variant means (queued with a pid), and a new kind
compiles with no reader updated. With the union a new variant is a compile error in each
`switch`.

Check: review. Look for a new `kind`, `state` or `type` field next to optional fields.

<a id="d6"></a>

### D6. Decode text once at the edge, then pass the enum

A closed set that enters as text becomes an enum in the function that receives it. An unknown
word is an error there.

Wrong:

```zig
fn wrong_turns_max(agent: []const u8) u32 {
    if (std.mem.eql(u8, agent, "supervisor")) return 400;
    if (std.mem.eql(u8, agent, "oracle")) return 40;
    return 150; // "worker", and also every misspelled or new word
}
```

Right:

```zig
const Agent = enum {
    supervisor,
    worker,
    oracle,

    fn from_text(text: []const u8) error{UnknownAgent}!Agent {
        return std.meta.stringToEnum(Agent, text) orelse error.UnknownAgent;
    }

    fn turns_max(agent: Agent) u32 {
        return switch (agent) {
            .supervisor => 400,
            .worker => 150,
            .oracle => 40,
        };
    }
};
```

Exception: user content (a prompt, file text, a search query) and open sets (ids, names; these
get a typed id) stay text.

Why: the test of this card passes "orcale" to both forms. The wrong form answers 150, the
worker limit. The right form answers `error.UnknownAgent`. More decode forms: comptime.md
section 1.

Check: the D6 command.

## Safety and asserts

<a id="s4"></a>

### S4. Name the error set of a public function

Wrong:

```zig
pub fn wrong_port_parse(text: []const u8) !u16 {
    return port_parse(text);
}
```

Right:

```zig
pub const PortError = error{ Empty, NotNumber, TooLarge };

pub fn port_parse(text: []const u8) PortError!u16 {
    if (text.len == 0) return error.Empty;
    var port: u32 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return error.NotNumber;
        port = port * 10 + (byte - '0');
        if (port > std.math.maxInt(u16)) return error.TooLarge;
    }
    return @intCast(port);
}

fn port_error_text(err: PortError) []const u8 {
    return switch (err) { // no `else`: a new member of the set is a compile error here
        error.Empty => "the port is empty",
        error.NotNumber => "the port is not a number",
        error.TooLarge => "the port is above 65535",
    };
}
```

Exception: a private function, a test, and `main`.

Why: with an inferred set, a new failure in a callee changes the public API with no diff line,
and a caller needs `else` in its `switch`, which then hides the new failure. Merged sets and
diagnostics: style-safety.md section 4.

Check: the S4 command.

<a id="s5"></a>

### S5. Handle every error; never write `catch {}`

Wrong:

```zig
fn wrong_add_all(counter: *Counter, amounts: []const u32) void {
    for (amounts) |amount| counter.add(amount) catch {};
}
```

Right:

```zig
fn add_all(counter: *Counter, amounts: []const u32) error{Overflow}!void {
    for (amounts) |amount| try counter.add(amount);
}
```

Exception: a function that must return `void` (a callback, a thread entry) names each expected
error in a `switch` arm with the reason, and logs the rest (style 19). `catch unreachable` needs
a comment that proves no failure is left (a buffer sized for the longest text).

Why: the wrong form returns as if all amounts were added; the test of this card shows a total
that lost one. The caller cannot retry, report or stop.

Check: the S5 command.

## Control flow, limits and names

<a id="c2"></a>

### C2. Count every retry and fail at a named limit

Wrong:

```zig
fn wrong_take_retry(feed: *Feed) u32 {
    while (true) return feed.take() catch continue; // never ends while the feed stays busy
}
```

Right:

```zig
const RETRY_COUNT_MAX = 3;

fn take_retry(feed: *Feed) error{RetryLimit}!u32 {
    for (0..RETRY_COUNT_MAX) |_| {
        return feed.take() catch |err| switch (err) {
            error.Busy => continue,
        };
    }
    return error.RetryLimit;
}
```

Exception: the one event loop of a program, which ends on a stop request.

Why: a peer that stays busy turns the wrong form into a hang with no error and no log. The
limit turns it into an error that names the place. Loops over data and explicit stacks:
style 6.

Check: the C2 command, and review of each new queue, buffer and input for its limit.

<a id="c10"></a>

### C10. Store `u32`; convert once, next to the limit

Wrong:

```zig
const WrongSpan = struct { start: usize, len: usize };
```

Right:

```zig
const TEXT_SIZE_MAX = 1 << 24;

const Span = struct {
    start: u32,
    len: u32,

    fn from(text: []const u8, needle: u8) error{TextTooLarge}!?Span {
        if (text.len > TEXT_SIZE_MAX) return error.TextTooLarge;
        const start = std.mem.findScalar(u8, text, needle) orelse return null;
        return .{ .start = @intCast(start), .len = @intCast(text.len - start) };
    }
};
```

Exception: a local that holds a slice `len`, a `for (0..n)` index, or an argument of a std or C
API keeps `usize`.

Why: the stored record is half the size (8 bytes against 16), and the one `@intCast` stands
below the check that proves it cannot fail. A cast far from its limit is illegal behavior in
ReleaseFast when the input grows.

Check: the C10 command.

<a id="c12"></a>

### C12. `[ymir]` Name the interface; do not add an `anytype` parameter

Wrong:

```zig
fn wrong_write_pair(w: anytype, key: []const u8, value: u32) !void {
    try w.print("{s}={d}\n", .{ key, value });
}
```

Right:

```zig
fn write_pair(w: *std.Io.Writer, key: []const u8, value: u32) std.Io.Writer.Error!void {
    try w.print("{s}={d}\n", .{ key, value });
}
```

Exception: the cases of style-safety.md section 5 (a comptime-generic container or a function
that reads `@typeInfo` of its argument).

Why: `anytype` hides what the function needs, compiles one copy per caller type, infers the
error set (S4), and reports a wrong argument inside the body, not at the call.

Check: the S4 command (it also finds `: anytype`).

## Memory and allocators

<a id="m3"></a>

### M3. Reserve before the commit, then append with no error path

Wrong:

```zig
try table.names.append(gpa, name);
try table.sizes.append(gpa, size); // a failure here leaves a name without a size
```

Right:

```zig
try table.names.ensureUnusedCapacity(gpa, 1);
try table.sizes.ensureUnusedCapacity(gpa, 1);
errdefer comptime unreachable; // no failure after this line
table.names.appendAssumeCapacity(name);
table.sizes.appendAssumeCapacity(size);
```

Exception: a single append that is the only state change of the function.

Why: two arrays that must agree stop agreeing when the second allocation fails. The test of this
card runs the right form under `checkAllAllocationFailures` with an assert on the two lengths.

Check: review. For each new function with two or more `try` lines that change state, name the
state after a failure of each.

## Tests

<a id="t3"></a>

### T3. Return a named error when a fixture lookup fails

Wrong:

```zig
fn wrong_fixture_port(name: []const u8) u16 {
    for (FIXTURES) |fixture| if (std.mem.eql(u8, fixture.name, name)) return fixture.port;
    unreachable;
}
```

Right:

```zig
fn fixture_port(name: []const u8) error{FixtureMissing}!u16 {
    for (FIXTURES) |fixture| if (std.mem.eql(u8, fixture.name, name)) return fixture.port;
    return error.FixtureMissing;
}

test "T3: a missing fixture key fails the test without a panic" {
    try std.testing.expectError(error.FixtureMissing, fixture_port("smtp"));
}
```

Why: `unreachable` and `.?` on a missing key are a panic. The run then reports a crash of the
test binary with no test name, and the tests after it do not run.

Check: the T3 command, in test files.

<a id="t13"></a>

### T13. Keep an exact comparison exact

Wrong:

```zig
try std.testing.expect(std.mem.startsWith(u8, actual, "Blocked by the role policy"));
```

Right:

```zig
try std.testing.expectEqualStrings(
    "Blocked by the role policy: a worker writes only in its worktree.",
    actual,
);
```

Exception: none for a text that a model or a user sees (H8). A text with a run-specific part
(a temp path, a duration) compares each fixed part exactly and parses the variable part.

Why: the test of this card shows a text that lost its last word and still passes the prefix
check. The expected strings of this project are the contract of the model-visible texts.

Check: the T13 command.
