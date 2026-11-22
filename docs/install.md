# Install

This page tells how to get ymir, check it, start it, update it and remove it.

## Systems

| System | ymir-server | ymir-tui |
|---|---|---|
| macOS (arm64, x86_64) | yes | yes |
| Linux (x86_64, aarch64) | yes | yes |
| Windows (x86_64) | `script` and the other command line tools; no host yet | not yet |

The OS sandbox needs `/usr/bin/sandbox-exec` on macOS (part of the system) and `/usr/bin/bwrap` on Linux.

## The release folder

A release has one folder per system, `ymir-VERSION-OS-ARCH`. `tools/release.lua` makes it. It holds:

| File | What it is |
|---|---|
| `ymir-server` | the server: the host, the runners and the command line tools |
| `ymir-tui` | the terminal client (not on Windows yet) |
| `libfff_c.dylib`, `libfff_c.so` | the file search library; the server loads it from the folder of its binary |
| `libfff_c-LICENSE` | the licence of the file search library |
| `LICENSE`, `THIRD_PARTY.md`, `licenses/` | ymir's licence and the licences of the packages in the binaries |
| `SHA256SUMS` | the sha256 of every other file |

Without `libfff_c`, the file search uses `rg` when it is on PATH, else its own walk.

## Verify the download

Check the files before you run them. Compare `SHA256SUMS` with the release page, then check each file:

```
cd ymir-VERSION-OS-ARCH
shasum -a 256 -c SHA256SUMS
```

On Linux, `sha256sum -c SHA256SUMS` does the same. Each line must say `OK`.

On Windows, in PowerShell, compare each hash with its line in `SHA256SUMS`:

```
Get-FileHash -Algorithm SHA256 .\ymir-server.exe
```

## Unsigned binaries

The binaries are not signed yet. Signing is a later item. Each system warns before it runs an unsigned download.

- **macOS.** Gatekeeper refuses a downloaded binary that has the quarantine flag. Check the sums first, then remove
  the flag: `xattr -d com.apple.quarantine ymir-server ymir-tui libfff_c.dylib`. Or open System Settings, Privacy &
  Security, and click Open Anyway.
- **Windows.** SmartScreen says "Windows protected your PC". Click More info, then Run anyway. For a zip, open its
  Properties and set the Unblock check box before you unpack it.

## Put it on PATH

Keep `ymir-server`, `ymir-tui` and `libfff_c.*` in one folder: the client starts the server beside its own binary,
and the server loads the library beside its own binary.

```
mkdir -p ~/.local/bin
cp ymir-server ymir-tui libfff_c.* ~/.local/bin/
ymir-server --version
```

## Build from source

You need Zig 0.17.1 (`build.zig.zon` pins it). Run the build from the repository root:

```
zig build -Doptimize=ReleaseFast
```

The binaries go to `zig-out/bin`. The first build fetches the packages of `build.zig.zon` into `zig-pkg/`. To make a
release folder with the checksums and the licences, run `ymir-server script tools/release.lua`
([docs/scripts.md](scripts.md#project-scripts)).

## Updates

ymir does not check for updates by itself. To check, run:

```
ymir-server update --check
```

It reads the latest release of the repository that the build names (the build option `-Drelease_repo`) from GitHub
and compares its tag with this build's version (`server/src/update.zig`). It only reports: download the new folder,
verify it and replace the old files. A build with no repository says so and stops. The check waits at most 30 s
for GitHub.

## Uninstall

1. Delete the binaries and `libfff_c.*` from your PATH folder.
2. Delete the state root: `~/.ymir` on macOS and Linux, `%LOCALAPPDATA%\ymir` on Windows.
3. Delete `<root>/.ymir/local/` in each project. Keep `<root>/.ymir/settings.json` if your repository commits it.

[docs/privacy.md](privacy.md) lists each file that ymir writes.
