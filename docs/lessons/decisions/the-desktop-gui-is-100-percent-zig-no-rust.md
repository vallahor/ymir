# The desktop GUI is 100% Zig in ui/ymui, ui/app, and ui/gui (no Rust)

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

A previous Rust/Rune GUI workspace in `gui/` caused sessions to assume the desktop GUI should be
built in Rust with Cargo/Rune/GPUI dependencies instead of Zig.

## Cause

User decision 2026-12-18: zero Rust and zero Rust dependencies anywhere in Ymir. The desktop GUI
stays 100% native Zig inside `ui/ymui/`, `ui/app/`, and `ui/gui/`. External frameworks such as
Rune (`anomalyco/rune`) and GPUI are architectural and design references only — never direct
dependencies. Embedded terminal support stays in Zig (`shared/vt/` or `libghostty` via Zig build,
as previously configured before commit `a93e199fb`).

## Fix

Removed the `gui/` Rust/Rune workspace, the `gui_rs`/`run_gui_rs`/`gui_rs_check`/`gui_rs_test`
build steps, and the superseded Rust GUI decision file
`the-desktop-gui-is-rebuilt-in-rust-on-rune-in-gui.md`. Desktop GUI development continues
exclusively in Zig under `ui/ymui/`, `ui/app/`, and `ui/gui/`, talking to `ymir-server` over the
wire (`ui/client/`).
