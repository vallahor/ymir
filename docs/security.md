# Security

This page describes what ymir lets an agent do and how a user changes it. How the check works inside is chapter 6
of [how-ymir-works.md](how-ymir-works.md#6-policy).

## Policy

The policy decides on every tool call before it runs: allow, ask or deny. It decides on actions, never on tool
names, so the same rule holds for a direct call, a codemode script, a helper, bash and an MCP tool. A tool that
ymir does not know is denied.

## Rules

A policy is the settings key `policy`, in any settings file:

```json
{
  "policy": {
    "rules": [
      { "deny": "exec git push *", "why": "the parent merges" },
      { "ask": "file.write docs/**" },
      { "allow": "exec zig build *" }
    ],
    "ask_timeout_s": 600
  }
}
```

A rule is a decision and a pattern: `<kind> <target>`. The kinds are `exec`, `file.read`, `file.write`, `net`,
`git`, `signal`, `secret`, `spawn`, `msg`, `plan` and `mcp`.

- `exec` patterns are words in order. `*` as the last word matches the rest; `a|b` matches either word; a word with
  `*` inside matches like a file name.
- File patterns are paths. `*` matches inside one folder, `**` matches any depth, and `/` and `\` are the same
  separator. A relative pattern starts at the workspace, and `~/` at the home folder. `@project`, `@workspace`
  (also `@worktree`) and `@tmp` are named path sets; the floor uses `@ymir_state` and `@secrets`.
- `git` patterns are the sub-command and its risky flag: `push.force`, `reset.hard`, `worktree.remove`.
- `why` is shown to the model with the refusal.

Inside one layer the strongest decision wins (deny over ask over allow), then the longest pattern.

## Layers and the floor

The settings files of the layers are in [configuration.md](configuration.md#layers).

| Layer | From | It may |
|---|---|---|
| floor | built in | deny; nobody removes it |
| global | the global settings file | decide |
| project shared | the project file in the repository | only add a deny or an ask |
| project local | the project's local file | decide |
| session | the session's settings | decide |
| worker chain | the parents of a worker | only add a deny or an ask |
| role | built in | a worker writes only in its worktree and temp folder, and asks before a push |

The most local user layer with a matching rule decides: session, then project local, then global. A shared file
comes with a repository that someone else wrote, so it can only narrow: it never allows what a user layer denies or
asks. A policy that does not parse closes its layer: the layer denies everything until it is fixed, and the error
names the file.

The floor holds in every mode, also in `full`:

- ymir's own state (databases, settings, policy files) is written only by ymir;
- credentials (`~/.ssh`, `~/.aws`, `.env` files and similar) are neither read nor written;
- no command runs as another user (`sudo`, `doas`);
- `dd` and `mkfs` do not run, and the keychain is not read.

## Modes

The settings key `mode` (or `YMIR_SECURITY`) gives the decision when no rule matches:

| Mode | When no rule matches |
|---|---|
| `read-only` | only programs that read run; nothing is written |
| `ask` | asks; reads inside the workspace pass |
| `auto` (default) | allows |
| `full` | allows |

## Asks

In the main session an ask shows a card to every client that drives the session. The first answer wins: `once`
allows this call, `deny` refuses it. Any later answer gets `conflict`. An interrupt cancels an open card. A worker
cannot show a card yet: its ask is a deny, and the refusal names the rule and its reason, so the worker can report
the block to its parent.

## Scripts

Before a codemode script runs, each call whose argument is a table of literals is checked. If one is denied, no
statement of the script runs, and the refusal names every refused call and each rule once, so one rewrite fixes
them all. A call with a computed argument is checked when it runs.

## The audit log

Every deny and every ask writes one row in the session's `policy_event` table: the time, the tool, the action, the
rule and its layer, and for an ask the answer and who gave it. Tokens and keys in commands are masked before the
row is written. Allowed calls write no row.

## The policy block

When a layer has a deny or ask rule, the model gets the rules in its system text, at most 1024 bytes of rule lines;
the rest is counted. A rule that a more local user layer covers is left out. A change during a session reaches the
model as one notice. `YMIR_POLICY_SECTION=0` turns the block off; it exists only for benchmark control runs.
