# The desktop GUI is rebuilt in Rust on Rune, in gui/

- Created: 2026-12-16
- Updated: 2026-12-16
- Verified: not yet

## Symptom

The desktop GUI is to be written again, and a framework had to be picked for it.

## Cause

User decision 2026-12-16: rebuild the desktop GUI in Rust on the Rune framework
(`https://github.com/anomalyco/rune`), and on no other UI framework (no GPUI, iced, egui or tauri).

## Fix

The new GUI lives in `gui/` at the repo root: a Cargo workspace (`ymir-wire`, `ymir-gui`) that
pins every Rune crate to one git rev and its own Rust toolchain. It talks to the server only
through the wire. `zig build gui_rs`, `run_gui_rs`, `gui_rs_check` and `gui_rs_test` build, run,
lint and test it. The Zig GUI in `ui/gui/` stays as the live reference and is not changed by this
work.

For the desktop GUI, this 2026-12-16 user decision supersedes three earlier decisions:
`the-gui-leaves-the-ymir-repo-and-lives-in-ymir-gui.md`,
`bloat-cut-decisions-12-10-gui-is-ymir-gui-tui-is-ymir-lsp-an.md` and
`focus-is-the-ymir-server-and-the-tui-the-gui-lives-in-ymir-g.md`. The desktop GUI lives in this
repo again, in `gui/`, and gets work.
