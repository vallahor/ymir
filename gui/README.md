# ymir-gui (Rust, Rune)

The new Ymir desktop GUI, written in Rust on [Rune](https://github.com/anomalyco/rune). Every Rune
crate is pinned to one git rev in `Cargo.toml`; `rust-toolchain.toml` pins Rust 1.99.1. The Zig
GUI in `ui/gui/` stays the live reference.

## Crates

- `crates/ymir-wire`: the wire (JSON-RPC 2.0, one JSON object per line) with no Rune dependency:
  the vocabularies as enums (`types.rs`), framing and decode (`jsonrpc.rs`), the line reader and
  the `Transport` trait (`transport.rs`), and `FakeHost`, an in-memory host for tests (`fake.rs`).
- `crates/ymir-gui`: the app. `theme.rs` (Targino when dark, GitHub Light when light), `lib.rs`
  (`State`, `view`, `spec()` with the scenes `empty`, `sessions` and `light`, `app()`), and
  `main.rs` (the `ymir-gui-rs` binary).

## Build, run, check

From the repo root:

```sh
zig build gui_rs                      # cargo build
zig build run_gui_rs                  # open the window
zig build run_gui_rs -- --list-scenes
zig build run_gui_rs -- --scene sessions --snap gui/captures/new/sessions.png
zig build gui_rs_check                # cargo fmt --check, cargo clippy -D warnings
zig build gui_rs_test                 # cargo test --workspace
```

`gui/target/` and `gui/captures/` are not committed.
