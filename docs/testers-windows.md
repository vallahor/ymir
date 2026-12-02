# ymir on Windows: notes for testers

This is a test build of ymir for Windows 11 (x86_64 or ARM64). It is unsigned and not complete.

## Start

1. Unzip `ymir-VERSION-windows-ARCH.zip` to a folder of your choice, for example `C:\ymir`. If Windows blocks the
   zip, open its Properties and set Unblock before you unzip. SmartScreen can say "Windows protected your PC": click
   More info, then Run anyway.
2. Optional: check the files. In PowerShell, in the folder: `Get-FileHash -Algorithm SHA256 .\ymir.exe` and compare
   with the line in `SHA256SUMS`.
3. Run `ymir.exe`. It starts the `ymir-server.exe` beside it (the host) when no host runs.
   - A bare launch shows the home screen with your projects.
   - To open a folder as a project: `ymir.exe C:\path\to\folder`, or open it from the home screen.

## Set a model

The model needs a provider key. The providers built in are `anthropic` (`ANTHROPIC_API_KEY`) and `openai`
(`OPENAI_API_KEY`). Set the key in one of these ways:

- In the GUI: Settings → Providers.
- As a user environment variable, then start `ymir.exe` again (close the host first, see below):
  `setx ANTHROPIC_API_KEY "sk-ant-..."` in a new PowerShell window.
- In the env file, one `KEY=value` per line. Its path is the variable `YMIR_ENV_FILE` when set, else
  `%HOME%\.ymir\env`. Windows does not set HOME by default: without it the file is `\.ymir\env` at the root of the
  current drive (`C:\.ymir\env`). Set `YMIR_ENV_FILE` to a full path to choose the file.

Then pick the model in the GUI ("Select model"), or for one prompt in a console:
`.\ymir-server.exe -p "reply with the word ok"` with `$env:YMIR_MODEL = "anthropic/claude-sonnet-4-6"`.

The Claude subscription (`claude-subscription`) is a plugin. It is not in this zip. If you have the plugin folder, a
tester can install it with `ymir-server.exe plugin install FOLDER`, then `plugin trust claude-subscription` and
`plugin enable claude-subscription`, and set the user variable `YMIR_CLAUDE_ACCESS_TOKEN`.

## Where things are

- State (databases, the host's pipe, plugins): `%LOCALAPPDATA%\ymir`. `YMIR_STATE_DIR` or `--state DIR` moves it.
- Settings of all projects: `%USERPROFILE%\.ymir\settings.json`.
- Sessions of a project: `.ymir\local\sessions` in the project folder.
- Logs: each session's runner writes `%LOCALAPPDATA%\ymir\run\host\runner-SESSION.log`. The host that `ymir.exe`
  starts writes no log. To see the host's messages, start it yourself in a PowerShell window first:
  `.\ymir-server.exe --host`, then start `ymir.exe`.
- To stop the host: close `ymir.exe`, then end `ymir-server.exe` in Task Manager.

## Report a bug

Open an issue in the ymir repository, or send it to the person who gave you this build. Give:

- the zip name (it holds the version) and Windows version and CPU (x86_64 or ARM64);
- what you did, what you expected and what happened;
- a screenshot, and the runner log of the session (see above). Remove keys and private data first.

## Known issues

- No terminal client: `ymir-tui` is not built for Windows. Use `ymir.exe` or `ymir-server.exe -p PROMPT`.
- The window can open bigger than a small screen, so the prompt box is below the edge. Maximize the window
  (Win+Up), or start with `ymir.exe --size 1000x700`.
- A host that `ymir-server.exe -p` starts ends with its console session (for example when an ssh session ends).
- File search uses the fff library (`libfff_c.dll`) beside `ymir-server.exe`; without it, search falls back to
  `rg` on PATH, else to a slower built-in walk.

## Build from source

Install Zig 0.17.1 and git, clone the repository, and run from its root:

- The binaries alone: `zig build -Dgui -Doptimize=ReleaseFast install gui`. They go to `zig-out\bin`.
- The release folder and zip, from any system:
  `zig build release -Dtarget=x86_64-windows -Dgui -Doptimize=ReleaseFast` (or `-Dtarget=aarch64-windows`).
  They go to `zig-out\release`: the folder `ymir-VERSION-windows-ARCH`, its zip and `SHA256SUMS`. Add
  `-Dversion=V` to set the version.
