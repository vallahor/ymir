# ymir-gui (Rust, Rune)

The new Ymir desktop GUI, written in Rust on [Rune](https://github.com/anomalyco/rune). Every Rune
crate is pinned to one git rev in `Cargo.toml`; `rust-toolchain.toml` pins Rust 1.99.1. The Zig
GUI in `ui/gui/` stays the live reference.

## Crates

- `crates/ymir-wire`: the wire (JSON-RPC 2.0, one JSON object per line) with no Rune dependency:
  the vocabularies as enums (`types.rs`), framing and decode (`jsonrpc.rs`), the line reader and
  the `Transport` trait (`transport.rs`), the pure reducers `sessions.rs` and `timeline.rs`, the
  `Client` (`client.rs`: handshake, request ids, replies), the socket transport with its I/O
  thread and reconnect backoff (`socket.rs`), `FakeHost`, an in-memory host for tests
  (`fake.rs`), and the records tests and scenes share (`fixtures.rs`).
- `crates/ymir-gui`: the app. `theme.rs` (Targino when dark, GitHub Light when light),
  `fixture.rs` (the sessions and turns of the scenes and tests), `lib.rs` (`State<T: Transport>`,
  `view`, `spec()` with the scenes `empty`, `sessions`, `light`, `timeline` and `streaming`,
  `app()`), and `main.rs` (the `ymir-gui-rs` binary).

The binary connects to the shared host socket, `STATE/run/host/server.sock` (STATE is
`YMIR_STATE_DIR`, else `~/.ymir`), and lists the sessions of the working folder. It does not
start a host yet: start one with `ymir-server --host` first. The
toolbar shows the connection state and the last error; the client connects again with backoff
(100 ms to 2 s) and sends `initialize` once on each new link.

## MVP limits

- No server requests: the client offers no approval or dialog capability in `initialize`, so
  turns that need an approval or a dialog do not go on from the GUI.
- No steering: while a turn runs, the composer offers Stop only; a new prompt waits for the end.
- Unix sockets only: there is no Windows named-pipe transport yet.
- One page of sessions: the `next` cursor of `project/sessions` is ignored.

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

## Demo script

`scripts/demo.json` is a Rune `--script` file: it clicks the session `s1`, types a prompt into
the composer and presses Enter. A scene has no host, so the prompt shows in the timeline at once:

```sh
zig build run_gui_rs -- --scene timeline --script gui/scripts/demo.json --snap gui/captures/new/demo.png
```

`gui/target/` and `gui/captures/` are not committed.
