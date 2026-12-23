# Prompt files

The texts that a model reads are `.zon` files in `server/src/prompts/`: `system`, `codemode`,
`examples`, `guides`, `topics`, `tools` and `specializations`. The build puts them in the binary.
A file on disk overrides them without a build.

## Override

- Order, for each key: `<project>/.ymir/prompts/<name>.zon`, then `~/.ymir/prompts/<name>.zon`,
  then the text in the binary. A file names only the keys that it changes:

  ```zon
  .{
      .consult = "The new text.",
  }
  ```

- A key that is not in the file of `server/src/prompts/` is an error, also a wrong type, an empty
  text, a text over 32 KiB and a file over 256 KiB. The session does not start, and the error names
  the file, the line and the key.
- `%{file.key}` puts another text in place and `%{name}` a value of the run. An override holds the
  same placeholders as the text that it replaces.
- A session reads the files once, at its first start, and keeps the texts in its `session.db`, also
  over a host restart. A change applies to new sessions.

## Approval

A repository can bring project files, so they have no effect before you approve them. The session
shows one notice with the command. The approval holds the project path and a hash of the files: an
edit needs a new approval. The user's files need none.

## Commands

- `ymir-server prompts export [--user|--project]` writes the texts of the binary (default: for the
  user). It does not replace a file. Delete the keys that you do not change: a key in a file stays
  the same when a new version changes its text.
- `ymir-server prompts check [--user|--project]` validates the files, and the names of the codemode
  functions in them.
- `ymir-server prompts trust` checks and approves the project files.

`--root DIR` names the project (default: the current folder), `--state DIR` the state root.
