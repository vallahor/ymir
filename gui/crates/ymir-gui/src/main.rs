//! `ymir-gui-rs`: opens the window. Rune's tooling flags (`--list-scenes`, `--scene NAME`,
//! `--snap FILE.png`, `--tree`) render headless instead.

#![forbid(unsafe_code)]

fn main() {
    ymir_gui::app().run();
}
