# Seven open differences: follow the reference, keep two internal bounds

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

Main held 7 Zig-only differences open on 2026-11-25 and asked the user.

## Cause

User 2026-11-25: 'sigo com sua recomendacao do que deve ser feito agora' (main decides; recommendation = follow the reference).

## Fix

1 Grammars (corrected 2026-11-25 after reading `a0301b53d:src/syntax_tree/builtin.odin:14-25`, `licences.odin:18`, `manifest.json`): the built-in set is the reference's: lua, odin, c, json, markdown, bash, python, javascript, typescript, go, rust, cpp, java, csharp, ruby, php, zig, yaml (the candidate has it; js/ts STAY built in). The download list is the reference manifest's other languages (toml, perl, gitignore, gitattributes, gitconfig, html, kotlin, swift, css, dockerfile, make, sql, nix, elixir, haskell, scala) with the reference pins; `Download` must not be empty; on project open, detect the languages and offer the missing ones. 2 Highlight: the server computes no spans for tool items; the client colours with tree-sitter; lands with the client highlighter so pixels do not change. 3 Grep rule V: reverted; backend rows print as in the reference. 4 Bash 64 live groups and 5 the 16 MiB refusal scan bound: KEPT as approved internal bounds. 6 Scout watch mask: the reference mask. 7 YMIR_OUTCOME with a leading -piece starts from the empty set.
