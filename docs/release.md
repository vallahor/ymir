# Make a release

`zig build` makes the release files. A fresh machine with Zig 0.17.1 and git needs nothing else: no installed ymir and
no script. Run each command from the repository root.

## The commands

| Command | What it does |
|---|---|
| `zig build release_dry` | prints the plan of the release for this machine (or `-Dtarget`) and checks its inputs: the licence files, the packages, and a licence entry or a reason for each dependency (`tools/release/plan.zig`). It builds and writes nothing. |
| `zig build release` | builds stripped ReleaseFast binaries for this machine (or `-Dtarget`) and makes one release |
| `zig build release_all` | makes the releases of every system from this machine, each with and without fff. The fff library of each system comes from its npm package (`build.zig.zon`), so no Rust build is needed; a system without its library fails the step and gets no fff archive. |

Options of the three steps:

| Option | Effect |
|---|---|
| `-Dtarget=T` | the system of the release: `aarch64-macos`, `x86_64-macos`, `x86_64-linux-gnu.2.29`, `aarch64-linux-gnu.2.29`, `x86_64-windows` or `aarch64-windows`. A Linux release always links glibc 2.29 ([install.md](install.md#systems)). |
| `-Dversion=V` | the version `YEAR.wWEEK.dDAY.LN-CHANNEL` ([install.md](install.md#versions)). Default: the tag `v<version>` of the channel at HEAD, else today's UTC date with the next free build counter of the day and channel among the git tags; `+dirty` when the tree has changes. |
| `-Drelease_channel=stable` | the channel of the default version (default `nightly`) |
| `-Drelease_fff=FILE` | the fff library to ship. Default: `YMIR_FFF_LIB` for a release of this machine, else the npm package of the system (`build.zig.zon`) |
| `-Drelease_no_fff` | the variant without the fff library |
| `-Drelease_repo=OWNER/REPO` | the repository of `ymir-server update --check` (default `vallahor/ymir`) |
| `-Drelease_out=DIR` | the output folder (default `zig-out/release`) |
| `-Drelease_jobs=N` | `-jN` for the nested build |
| `-Drelease_debug` | builds Debug: a check of the steps, never a release |
| `-Drelease_macos_sign=ID` | signs macOS binaries with `/usr/bin/codesign` (Hardened Runtime + `packaging/macos/*.entitlements` for real identities, or `-` for ad-hoc) before summing and zipping |
| `-Drelease_macos_notarize_profile=P` | submits the macOS zip to `xcrun notarytool submit --wait` using keychain profile `P` (requires a non-ad-hoc `-Drelease_macos_sign`) |
| `-Drelease_windows_sign_thumbprint=SHA1` | signs Windows `.exe` and `.dll` files with `signtool.exe` (SHA-256 + RFC 3161 timestamp) before summing and zipping |
| `-Drelease_windows_timestamp_url=URL` | RFC 3161 timestamp server URL for Windows signing (default `http://timestamp.digicert.com`) |
To build and restart `main` (or another revision) before a release: `zig build restart` (`-Dbuild_only` to build without restarting; [gate.md](gate.md#restart-and-build)).

## The files

Each release is the folder `OUT/NAME` ([install.md](install.md#the-release-folder)), its zip `OUT/NAME.zip` and the
zip's line in `OUT/SHA256SUMS`. The lines of the other zips in `OUT/SHA256SUMS` stay, so the runs of all systems can
share one OUT. NAME is:

| Variant | NAME |
|---|---|
| with the fff library | `ymir-VERSION-OS-ARCH` |
| without the fff library | `ymir-VERSION-OS-ARCH-nofff` |

`ymir-server update --install` takes `ymir-VERSION-OS-ARCH.zip` of its system, the variant with fff. OS is `macos`,
`linux` or `windows`; ARCH is `aarch64` or `x86_64`. The binaries are stripped (and unsigned unless a signing option
above is passed).

The desktop GUI binary (`ymir-gui`) builds from this repository (`zig build gui -Doptimize=ReleaseFast` or
`zig build -Dui=gui -Doptimize=ReleaseFast`) and connects to `ymir-server`. On macOS, `zig build macos_app`
(with optional `-Dmacos_sign=ID`) assembles `zig-out/Ymir.app` with `Info.plist`, `ymir-gui`, `ymir-server`, and
`libfff_c.dylib`.
## Publish

1. Check that the tree has no changes (`git status`), else the version gets `+dirty`.
2. Pick the version: `zig build release_dry` prints it. Tag the commit with `v` and that version
   (`git tag v2026.w49.d4.a1-nightly`), so that every system takes the same version.
3. Make the releases: `zig build release_all -Doptimize=ReleaseFast`, or on each system
   `zig build release -Doptimize=ReleaseFast` and `zig build release -Doptimize=ReleaseFast -Drelease_no_fff`
   with the same `-Drelease_out`.
4. Check the sums: `cd zig-out/release && shasum -a 256 -c SHA256SUMS`.
5. Push the tag, make the GitHub release of that tag, and upload every `.zip` and the one `SHA256SUMS` of OUT.
