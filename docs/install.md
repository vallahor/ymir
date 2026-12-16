# Install

This page tells how to get ymir, check it, start it, update it and remove it.

## Systems

| System | ymir-server | ymir-tui | Default `ymir` |
|---|---|---|---|
| macOS (arm64, x86_64) | yes | yes | print client |
| Linux (x86_64, aarch64) | yes | yes | print client |
| Windows (x86_64) | `script` and the other command line tools; no host yet | not yet | none |

The OS sandbox needs `/usr/bin/sandbox-exec` on macOS (part of the system) and `/usr/bin/bwrap` on Linux.

On Linux, ymir-server links glibc dynamically, so native plugins (`.so`) load. The Linux releases
need glibc 2.29 or later: `zig build release` builds them for `x86_64-linux-gnu.2.29` and
`aarch64-linux-gnu.2.29`, the lowest version their symbols need (`pow` in libm). On glibc 2.28
(Debian 10) ymir-server stops at the start: "version `GLIBC_2.29' not found". A build from source
for the native target can need the glibc of the build machine.

## The release folder

A release has one archive per system, `ymir-VERSION-OS-ARCH.zip`, and one `SHA256SUMS` with the sha256 of each
archive. `zig build release` makes them ([release.md](release.md)). The archive holds one folder, `ymir-VERSION-OS-ARCH`, with:

| File | What it is |
|---|---|
| `ymir-server` | the server: the host, the runners and the command line tools |
| `ymir-tui` | the terminal client (not on Windows yet) |
| `ymir` | runs the terminal UI or `ymir -p PROMPT` without a screen on POSIX. The desktop GUI (`ymir-gui`) builds from this repository with `zig build gui` (or `zig build -Dui=gui`). |
| `libfff_c.dylib`, `libfff_c.so` | the file search library; the server loads it from the folder of its binary |
| `libfff_c-LICENSE` | the licence of the file search library |
| `LICENSE`, `THIRD_PARTY.md`, `licenses/` | ymir's licence and the licences of the packages in the binaries |
| `SHA256SUMS` | the sha256 of every other file |

A variant without the file search library, `ymir-VERSION-OS-ARCH-nofff.zip`, has the same files except
`libfff_c.*` and its licence. Without `libfff_c`, the file search uses `rg` when it is on PATH, else its own walk.

## Verify the download

Check the files before you run them. First check the archive with the `SHA256SUMS` of the release page:

```
shasum -a 256 -c --ignore-missing SHA256SUMS
```

Then unpack it and check each file with the `SHA256SUMS` of the folder:

```
unzip ymir-VERSION-OS-ARCH.zip
cd ymir-VERSION-OS-ARCH
shasum -a 256 -c SHA256SUMS
```

On Linux, `sha256sum -c SHA256SUMS` does the same. Each line must say `OK`.

On Windows, in PowerShell, compare each hash with its line in `SHA256SUMS`:

```
Get-FileHash -Algorithm SHA256 .\ymir-server.exe
```

## Unsigned binaries

Default local and release builds are unsigned unless a signing option is passed (`docs/release.md`). Each OS applies
its own checks:

- **macOS.** Gatekeeper refuses a downloaded unsigned binary that has the quarantine flag: check the sums first, then
  remove the flag (`xattr -d com.apple.quarantine ymir-server ymir-tui libfff_c.dylib`) or click Open Anyway in System
  Settings → Privacy & Security. For local development builds of `ymir-gui`, assemble an `.app` bundle with
  `zig build macos_app` (optionally `-Dmacos_sign="<identity>"`, using `packaging/macos/*.entitlements` for Hardened
  Runtime) and enable your launching terminal under **System Settings → Privacy & Security → Developer Tools** so
  XProtect does not treat unsigned child chains as scripted execution.
- **Windows.** SmartScreen warns on unsigned downloads ("Windows protected your PC" → More info → Run anyway). For a
  zip, check **Unblock** in Properties (or run `Unblock-File`) before unpacking. Release builds can sign `.exe` and
  `.dll` files via Authenticode (`-Drelease_windows_sign_thumbprint`). Native plugins reuse a stable content-addressed
  path under `<state>\plugin-cache\<sha256>\` to avoid repeated Defender dropper scans and locked-DLL leaks.
- **Linux.** Verify archives with `sha256sum -c SHA256SUMS`. Native plugins load from the stable, read-only
  `<state>/plugin-cache/<sha256>/` cache so `fapolicyd`, AppArmor, and SELinux see one immutable path per plugin
  version. If `$HOME` is mounted `noexec`, pass `--state DIR` on an `exec`-mounted filesystem; loader policy denials
  report the underlying `dlerror()` detail instead of a generic missing-file error.
## Put it on PATH

Keep `ymir-server`, `ymir`, `ymir-tui` and `libfff_c.*` in one folder: the client starts the server beside its own binary,
and the server loads the library beside its own binary.

```
mkdir -p ~/.local/bin
cp ymir-server ymir ymir-tui libfff_c.* ~/.local/bin/
ymir-server --version
```

## Build from source

You need Zig 0.17.1 (`build.zig.zon` pins it). Run the build from the repository root:

```
zig build -Doptimize=ReleaseFast
```

The binaries go to `zig-out/bin`. The first build fetches the packages of `build.zig.zon` into `zig-pkg/`. To make a
release folder with the checksums and the licences, run `zig build release -Doptimize=ReleaseFast`
([release.md](release.md)). A Windows release, also from another system:
`zig build release -Dtarget=x86_64-windows -Doptimize=ReleaseFast` (or `-Dtarget=aarch64-windows`); the folder
`ymir-VERSION-windows-ARCH`, its zip and `SHA256SUMS` go to `zig-out/release`.

## Versions

A ymir version is the UTC date of its release, a build counter and a channel:
`YEAR.wWEEK.dDAY.LN-CHANNEL`, for example `2026.w49.d3.a1-nightly` (2026-12-02, a Wednesday).
`wWEEK` is the week of the year: week 1 holds January 1 and a new week starts on each Monday (not
the ISO week). `dDAY` is the week day, `d1` for Monday. `LN` counts the builds of that day and
channel: `a1` to `a9`, then `b1` up to `z9`. The channel is `stable` or `nightly`. No field has a
leading zero. A release tag is `v` and the version, and the release files are
`ymir-VERSION-OS-ARCH.zip`. `ymir-server --version` prints it. A build from source without
`-Dversion` is a local build: its version is `dev` (`shared/Version.zig`).

## Updates

ymir does not check for updates by itself. To check, run:

```
ymir-server update --check
```

It reads the latest release of the repository that the build names (the build option `-Drelease_repo`) from GitHub
and compares its tag with this build's version (`server/src/update.zig`): by date, then by build
counter. A build takes only a release of its own channel: stable takes stable, nightly takes
nightly. A `dev`
build has no version to compare. It only reports. A build with no
repository says so and stops. Source builds name no repository by default. Releases made with
`zig build release` use `vallahor/ymir` unless `-Drelease_repo=OWNER/REPO` overrides it. The check waits
at most 30 s for GitHub.

To install the latest release over this one, run:

```
ymir-server update --install
```

It does what `--check` does. When the release is newer, it also (`server/src/update_install.zig`):

1. Finds `ymir-VERSION-OS-ARCH.zip` for this system and `SHA256SUMS` among the files of the release. It downloads
   only files under `https://github.com/OWNER/REPO/releases/download/`, over HTTPS, and follows at most 3 redirects,
   each only to GitHub's file hosts. The archive may have at most 256 MiB, and each download may take at most 600 s.
2. Checks the sha256 of the archive against its line in `SHA256SUMS`. A wrong sum, a cut download or a release with
   no archive for this system stops the install, and no file changes.
3. Unpacks the programs into `.ymir-update/` beside the binary.
4. Replaces each program that is in the folder of this binary (`ymir-server`, and `ymir-tui`, `ymir` and `libfff_c.*`
   when they are there) by a rename. The old file stays as `NAME.old`; to go back, rename it to `NAME`. On Windows,
   the running `.exe` is renamed to `.old` first. When one rename fails, the files replaced before it go back.
5. Prints each file that it replaced. A running host keeps the old version until it starts again.

It does not add a program that the folder does not have, and it does not replace the licence files. It never runs by
itself.

## Uninstall

1. Delete the binaries and `libfff_c.*` from your PATH folder.
2. Delete the state root: `~/.ymir` on macOS and Linux, `%LOCALAPPDATA%\ymir` on Windows.
3. Delete `<root>/.ymir/local/` in each project. Keep `<root>/.ymir/settings.json` if your repository commits it.

[docs/privacy.md](privacy.md) lists each file that ymir writes.
