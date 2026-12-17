//! The host this GUI talks to. `YMIR_HOST_MODE` picks it: a private host (the default) that the
//! I/O thread starts as `ymir-server --host --exit-with-parent --ephemeral --state STATE`, or the
//! shared host at `STATE/run/host/server.sock`. The private host reads its stdin until it closes:
//! the `Host` keeps that pipe open while it lives, so the host ends with the transport.

use std::ffi::OsStr;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, ExitStatus, Stdio};
use std::sync::mpsc::{RecvTimeoutError, channel};
use std::time::Duration;

use crate::socket::{STATE_ENV, SocketTransport, shared_socket, state_dir};

pub const HOST_MODE_ENV: &str = "YMIR_HOST_MODE";
/// An explicit path of the server binary.
pub const SERVER_ENV: &str = "YMIR_SERVER";
/// The line the host writes on stdout when it listens; the socket path follows the prefix.
pub const READY_PREFIX: &str = if cfg!(windows) {
    "ready pipe:"
} else {
    "ready unix:"
};
pub const SERVER_NAME: &str = if cfg!(windows) {
    "ymir-server.exe"
} else {
    "ymir-server"
};
/// How long a new host has to write its ready line.
pub const START_TIMEOUT: Duration = Duration::from_secs(10);
/// How long a host has to exit after its stdin closes, before it is killed.
const STOP_TIMEOUT: Duration = Duration::from_secs(5);
const STOP_TICK: Duration = Duration::from_millis(20);

/// Which host the GUI connects to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostMode {
    /// A private host per GUI, started and stopped with it.
    Ephemeral,
    /// The shared host at `STATE/run/host/server.sock`, started by someone else.
    Shared,
}

impl HostMode {
    /// The mode of a `YMIR_HOST_MODE` value; no value or an empty one is `Ephemeral`.
    pub fn parse(value: Option<&str>) -> Result<HostMode, String> {
        match value.unwrap_or_default() {
            "" | "ephemeral" => Ok(HostMode::Ephemeral),
            "shared" => Ok(HostMode::Shared),
            other => Err(format!(
                "{HOST_MODE_ENV}={other} is not a host mode: use ephemeral or shared"
            )),
        }
    }
}

/// The socket path of a ready line, or `None` when `line` is not one.
pub fn parse_ready(line: &str) -> Option<&str> {
    line.trim_end_matches(['\r', '\n'])
        .strip_prefix(READY_PREFIX)
        .filter(|path| !path.is_empty())
}

/// The server binary: `YMIR_SERVER`, else the first `ymir-server` that `is_file` finds next to
/// this executable (`exe_dir`), in `cwd/zig-out/bin`, or on `PATH`. The error names the paths.
pub fn resolve_server(
    var: impl Fn(&str) -> Option<String>,
    exe_dir: Option<&Path>,
    cwd: &Path,
    is_file: impl Fn(&Path) -> bool,
) -> Result<PathBuf, String> {
    if let Some(explicit) = var(SERVER_ENV).filter(|value| !value.is_empty()) {
        return Ok(PathBuf::from(explicit));
    }
    let local: Vec<PathBuf> = exe_dir
        .map(Path::to_path_buf)
        .into_iter()
        .chain([cwd.join("zig-out").join("bin")])
        .map(|dir| dir.join(SERVER_NAME))
        .collect();
    let path_env = var("PATH").unwrap_or_default();
    let on_path = std::env::split_paths(OsStr::new(&path_env))
        .filter(|dir| !dir.as_os_str().is_empty())
        .map(|dir| dir.join(SERVER_NAME));
    local
        .iter()
        .cloned()
        .chain(on_path)
        .find(|candidate| is_file(candidate))
        .ok_or_else(|| {
            let searched: Vec<String> = local.iter().map(|p| p.display().to_string()).collect();
            format!(
                "{SERVER_NAME} not found in {} or on PATH: set {SERVER_ENV}",
                searched.join(", ")
            )
        })
}

/// What a private host starts with.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HostSpec {
    pub server: PathBuf,
    pub state: PathBuf,
    /// The working folder of the host: the project folder.
    pub project: PathBuf,
}

/// The transport of the GUI binary, from the environment (`var`). A mode, state folder or server
/// that is not there gives a transport that reports why as `Disconnected`.
pub fn host_transport(
    var: impl Fn(&str) -> Option<String>,
    exe_dir: Option<&Path>,
    project: &Path,
) -> SocketTransport {
    let plan = || -> Result<SocketTransport, String> {
        let mode = HostMode::parse(var(HOST_MODE_ENV).as_deref())?;
        let home = if cfg!(windows) {
            "LOCALAPPDATA"
        } else {
            "HOME"
        };
        let state = state_dir(&var)
            .ok_or_else(|| format!("no state folder for the host: set {STATE_ENV} or {home}"))?;
        Ok(match mode {
            HostMode::Shared => SocketTransport::new(shared_socket(&state)),
            HostMode::Ephemeral => SocketTransport::ephemeral(HostSpec {
                server: resolve_server(&var, exe_dir, project, Path::is_file)?,
                state,
                project: project.to_path_buf(),
            }),
        })
    };
    plan().unwrap_or_else(SocketTransport::unavailable)
}

/// A private host this process started. Dropping it closes the host's stdin and waits for it.
#[derive(Debug)]
pub struct Host {
    child: Child,
    stdin: Option<ChildStdin>,
    socket: PathBuf,
}

impl Host {
    /// Starts the host of `spec` and waits for its ready line, at most `START_TIMEOUT`.
    pub fn start(spec: &HostSpec) -> Result<Host, String> {
        let mut command = Command::new(&spec.server);
        command
            .args(["--host", "--exit-with-parent", "--ephemeral", "--state"])
            .arg(&spec.state)
            .current_dir(&spec.project)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        // Its own process group: a hang-up or Ctrl-C of the GUI's terminal does not reach it; it
        // ends when its stdin closes.
        #[cfg(unix)]
        std::os::unix::process::CommandExt::process_group(&mut command, 0);
        let mut child = command
            .spawn()
            .map_err(|error| format!("cannot start {}: {error}", spec.server.display()))?;
        let stdout = child.stdout.take();
        let mut host = Host {
            stdin: child.stdin.take(),
            child,
            socket: PathBuf::new(),
        };
        match stdout.map(read_ready) {
            Some(Ok(socket)) => {
                host.socket = socket;
                Ok(host)
            }
            Some(Err(reason)) => {
                host.kill();
                Err(format!("{}: {reason}", spec.server.display()))
            }
            None => {
                host.kill();
                Err("the host has no stdout".to_owned())
            }
        }
    }

    /// The socket path of the ready line.
    pub fn socket(&self) -> &Path {
        &self.socket
    }

    /// Whether the host process still runs.
    pub fn alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    /// Closes the host's stdin and waits for it to exit; kills it after `STOP_TIMEOUT`.
    pub fn stop(&mut self) -> Result<ExitStatus, String> {
        drop(self.stdin.take());
        let ticks = STOP_TIMEOUT.as_millis() / STOP_TICK.as_millis();
        for _ in 0..ticks {
            match self.child.try_wait() {
                Ok(Some(status)) => return Ok(status),
                Ok(None) => std::thread::sleep(STOP_TICK),
                Err(error) => return Err(format!("wait: {error}")),
            }
        }
        self.kill();
        Err("the host did not exit after its stdin closed: killed".to_owned())
    }

    fn kill(&mut self) {
        // An error means the process already ended; `wait` reaps it.
        let _killed = self.child.kill();
        let _waited = self.child.wait();
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        let _stopped = self.stop();
    }
}

/// Reads `stdout` on a thread until the ready line; the pipe closes with the thread. The caller
/// kills the host on an error, which also ends a read that still blocks.
fn read_ready(stdout: ChildStdout) -> Result<PathBuf, String> {
    let (tx, rx) = channel();
    std::thread::Builder::new()
        .name("ymir-host-ready".into())
        .spawn(move || {
            let found = BufReader::new(stdout)
                .lines()
                .map_while(Result::ok)
                .find_map(|line| parse_ready(&line).map(PathBuf::from));
            // The receiver is gone after a timeout: nothing waits for the line.
            let _sent = tx.send(found);
        })
        .map_err(|error| format!("cannot start the ready reader: {error}"))?;
    match rx.recv_timeout(START_TIMEOUT) {
        Ok(Some(socket)) => Ok(socket),
        Ok(None) | Err(RecvTimeoutError::Disconnected) => {
            Err("the host exited before its ready line".to_owned())
        }
        Err(RecvTimeoutError::Timeout) => {
            Err(format!("no ready line in {} s", START_TIMEOUT.as_secs()))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn env(pairs: &'static [(&'static str, &'static str)]) -> impl Fn(&str) -> Option<String> {
        move |name: &str| {
            pairs
                .iter()
                .find(|(key, _)| *key == name)
                .map(|(_, value)| (*value).to_owned())
        }
    }

    #[test]
    fn the_host_mode_is_ephemeral_unless_shared() {
        assert_eq!(HostMode::parse(None), Ok(HostMode::Ephemeral));
        assert_eq!(HostMode::parse(Some("")), Ok(HostMode::Ephemeral));
        assert_eq!(HostMode::parse(Some("ephemeral")), Ok(HostMode::Ephemeral));
        assert_eq!(HostMode::parse(Some("shared")), Ok(HostMode::Shared));
        let error = HostMode::parse(Some("Shared")).unwrap_err();
        assert!(error.contains("YMIR_HOST_MODE=Shared"), "{error}");
    }

    #[test]
    fn the_ready_line_gives_the_socket_path() {
        let line = format!("{READY_PREFIX}/s/run/h/1-ab/server.sock\n");
        assert_eq!(parse_ready(&line), Some("/s/run/h/1-ab/server.sock"));
        assert_eq!(parse_ready(&format!("{READY_PREFIX}\r\n")), None);
        assert_eq!(parse_ready("listening on /s"), None);
        assert_eq!(parse_ready(""), None);
    }

    #[cfg(unix)]
    #[test]
    fn the_server_is_found_in_order() {
        let exe = Path::new("/app/bin");
        let cwd = Path::new("/repo");
        let path = env(&[("PATH", "/usr/bin::/opt/bin")]);
        let only = |found: &'static str| move |candidate: &Path| candidate == Path::new(found);
        let resolve = |var: &dyn Fn(&str) -> Option<String>, found: &'static str| {
            resolve_server(var, Some(exe), cwd, only(found))
        };
        assert_eq!(
            resolve(
                &env(&[(SERVER_ENV, "/x/srv"), ("PATH", "/usr/bin")]),
                "none"
            ),
            Ok(PathBuf::from("/x/srv"))
        );
        // Every place has one: the first wins.
        assert_eq!(
            resolve_server(&path, Some(exe), cwd, |_: &Path| true),
            Ok(PathBuf::from("/app/bin/ymir-server"))
        );
        assert_eq!(
            resolve(&path, "/repo/zig-out/bin/ymir-server"),
            Ok(PathBuf::from("/repo/zig-out/bin/ymir-server"))
        );
        assert_eq!(
            resolve(&path, "/opt/bin/ymir-server"),
            Ok(PathBuf::from("/opt/bin/ymir-server"))
        );
        assert_eq!(
            resolve(&env(&[(SERVER_ENV, "")]), "/app/bin/ymir-server"),
            Ok(PathBuf::from("/app/bin/ymir-server"))
        );
        let error = resolve(&path, "none").unwrap_err();
        assert!(
            error.contains("/app/bin/ymir-server, /repo/zig-out/bin/ymir-server or on PATH"),
            "{error}"
        );
    }

    #[test]
    fn a_bad_mode_or_server_is_the_disconnected_reason() {
        use crate::transport::{ConnectionState, Inbound, Transport};
        let reason = |transport: SocketTransport| {
            let mut transport = transport;
            transport.start(std::sync::Arc::new(|| {}));
            match transport.poll() {
                Some(Inbound::State(ConnectionState::Disconnected { reason })) => reason,
                other => panic!("not disconnected: {other:?}"),
            }
        };
        let cwd = Path::new("/nowhere");
        let mode = reason(host_transport(
            env(&[(HOST_MODE_ENV, "both"), (STATE_ENV, "/s")]),
            None,
            cwd,
        ));
        assert!(mode.contains("YMIR_HOST_MODE=both"), "{mode}");
        let server = reason(host_transport(env(&[(STATE_ENV, "/s")]), None, cwd));
        assert!(server.contains("not found"), "{server}");
    }

    /// The real server of `zig build`, when it is there: a private host starts, answers
    /// `initialize`, and exits when its stdin closes.
    #[cfg(unix)]
    #[test]
    fn a_private_host_answers_and_exits_with_its_stdin() {
        use crate::client::Client;
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let server = root.join("zig-out/bin").join(SERVER_NAME);
        if !server.is_file() {
            eprintln!("skipped: no {} (run zig build)", server.display());
            return;
        }
        let state = std::env::temp_dir().join(format!("ymir-host-{}", std::process::id()));
        std::fs::create_dir_all(&state).unwrap();
        let spec = HostSpec {
            server,
            state: state.clone(),
            project: root,
        };
        let mut host = Host::start(&spec).expect("a ready host");
        assert!(host.alive());
        let mut client = Client::new(SocketTransport::new(host.socket().to_path_buf()), None);
        let (tx, rx) = channel::<()>();
        let tx = std::sync::Mutex::new(tx);
        client.start(std::sync::Arc::new(move || {
            let _sent = tx.lock().map(|tx| tx.send(()));
        }));
        while !client.ready() {
            rx.recv_timeout(Duration::from_secs(10))
                .expect("a wake in 10 s");
            client.pump();
            assert_eq!(client.error(), None);
        }
        assert!(client.transport().path().exists());
        drop(client);
        let status = host.stop().expect("the host exits by itself");
        assert!(status.success(), "{status}");
        let _gone = std::fs::remove_dir_all(&state);
    }
}
