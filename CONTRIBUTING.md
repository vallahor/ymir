# Contributing

Thank you for your help. This page tells how to build ymir, test a change and send it.

## Before you start

- Read [AGENTS.md](AGENTS.md): the layout, the code rules and the build steps. It applies to people and to agents.
- Zig code follows the skill `.agents/skills/zig-lang/SKILL.md` for Zig 0.17.1.
- For a large change, open an issue first and describe the change.

## Build and test

Run each step from the repository root, with Zig 0.17.1.

| Step | Command |
|---|---|
| type check, while you work | `zig build check` |
| the binaries | `zig build` |
| the tests of your change | `zig build test -Dfilter=NAME` |

Before a merge, the gate runs:

```
zig fmt --check --exclude zig-pkg . && zig build test && zig build conformance && zig build doc_check
```

The tests have zero leaks. A speed claim needs a measurement with `-Doptimize=ReleaseFast`.

## Rules

- Server behavior, codemode helpers and built-in tools are Zig. Lua is for the project scripts in `tools/`, test
  data and user plugins.
- Project scripts are Lua files, run by `ymir-server script FILE` on macOS, Linux and Windows. Do not add shell
  scripts. The scripts and the script library: [docs/scripts.md](docs/scripts.md).
- A closed set of values is an enum. Each loop, queue and buffer has a limit.
- Describe the code in its own terms.
- A change to a public behavior changes its doc in the same commit. `zig build doc_check` checks the docs.

## Commits and pull requests

- Write commit messages in ASD-STE100 (Simplified Technical English): short sentences, active verbs, one topic per
  sentence.
- One topic per pull request. Say what changed, why, and which checks you ran.
- A new package needs its licence in [THIRD_PARTY.md](THIRD_PARTY.md) and in the `LICENSES` table of
  `tools/release/plan.zig`.

## Security problems

Do not report a security problem in a public issue. See [SECURITY.md](SECURITY.md).
