# Mandatory grammars ship built in; the rest is offered per project

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

The Zig server shipped only the reference's built-in grammars; toml, html, css, tsx, sql, dockerfile, make and the git config files had no tree-sitter grammar without an install.

## Cause

User order 2026-11-25: the end user must get the languages and config formats that are in every tool chain compiled into the binary; only the rest is installed by the user in a project.

## Fix

Built in: javascript, typescript, tsx, python, c, cpp, java, csharp, go, rust, php, ruby, lua, bash, sql, html, css, json, yaml, toml, markdown, dockerfile, make, gitignore, gitattributes, gitconfig. zig and odin stay until the user rules with the size numbers. Offered as downloads: kotlin, swift, perl and the other manifest languages. This is a user-approved difference from the reference set (builtin.odin:14-25). Files matched by name (.gitignore, Dockerfile, Makefile) need a names lookup.

User, 2026-11-25 (later): zig and odin stay built in for now. The git grammars are only compiled in and used as any other grammar (gitignore, gitattributes, gitconfig). TODO, an enhancement after the server is 100% functional and faster than the reference: structured `git{}` answers from a tree-sitter grammar (diff, commit). Do not start it before that.

User, 2026-11-25: sql is NOT built in (13.5 MB of object code against about 2.4 MB for the nine other new grammars). It is a download offer, pinned at DerekStride/tree-sitter-sql v0.3.13.
