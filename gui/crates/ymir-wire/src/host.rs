//! The host this GUI talks to. `YMIR_HOST_MODE` picks it: a private host (the default) that the
//! I/O thread starts as `ymir-server --host --exit-with-parent --ephemeral --state STATE`, or the
//! shared host at `STATE/run/host/server.sock`. The private host reads its stdin until it closes:
//! the `Host` keeps that pipe open while it lives, so the host ends with the transport.

use std::ffi::OsStr;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStderr, ChildStdin, ChildStdout, Command, ExitStatus, Stdio};
use std::sync::mpsc::{Receiver, RecvTimeoutError, channel};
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
/// The most bytes of a host's stderr that a start-up error shows.
const STDERR_BYTES_MAX: u64 = 4096;
/// How long a host that failed to start has to give its last stderr bytes, after the kill.
const STDERR_WAIT: Duration = Duration::from_secs(1);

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

/// The `zig-out/bin` of the ymir checkout that built this crate. A development build of the GUI
/// finds the server of its own checkout there, never one of the opened project.
pub fn build_server_dir() -> PathBuf {
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
    // `<repo>/gui/crates/ymir-wire`: the repo root is three folders up.
    manifest
        .ancestors()
        .nth(3)
        .unwrap_or(manifest)
        .join("zig-out")
        .join("bin")
}

/// Whether `path` is a file this process can run: on unix, a file with an execute bit.
pub fn is_executable(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|meta| meta.is_file() && executable_mode(&meta))
}

#[cfg(unix)]
fn executable_mode(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o111 != 0
}

#[cfg(not(unix))]
fn executable_mode(_meta: &std::fs::Metadata) -> bool {
    true
}

/// The server binary: `YMIR_SERVER`, else the first `ymir-server` that `is_executable` finds next
/// to this executable (`exe_dir`), in `build_dir` (`build_server_dir`), or in an absolute `PATH`
/// folder. A relative `PATH` folder is skipped: it would run a binary of the opened project. The
/// error names every path it searched.
pub fn resolve_server(
    var: impl Fn(&str) -> Option<String>,
    exe_dir: Option<&Path>,
    build_dir: &Path,
    is_executable: impl Fn(&Path) -> bool,
) -> Result<PathBuf, String> {
    if let Some(explicit) = var(SERVER_ENV).filter(|value| !value.is_empty()) {
        return Ok(PathBuf::from(explicit));
    }
    let path_env = var("PATH").unwrap_or_default();
    let candidates: Vec<PathBuf> = exe_dir
        .into_iter()
        .chain([build_dir])
        .map(Path::to_path_buf)
        .chain(std::env::split_paths(OsStr::new(&path_env)).filter(|dir| dir.is_absolute()))
        .map(|dir| dir.join(SERVER_NAME))
        .collect();
    candidates
        .iter()
        .find(|candidate| is_executable(candidate))
        .cloned()
        .ok_or_else(|| {
            let searched: Vec<String> = candidates
                .iter()
                .map(|path| path.display().to_string())
                .collect();
            format!(
                "{SERVER_NAME} not found in {}: set {SERVER_ENV}",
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
                server: resolve_server(&var, exe_dir, &build_server_dir(), is_executable)?,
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
    /// Starts the host of `spec` and waits for its ready line, at most `START_TIMEOUT`. When the
    /// host fails before it, the error has the start of its stderr.
    pub fn start(spec: &HostSpec) -> Result<Host, String> {
        let mut command = Command::new(&spec.server);
        command
            .args(["--host", "--exit-with-parent", "--ephemeral", "--state"])
            .arg(&spec.state)
            .current_dir(&spec.project)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        // Its own process group: a hang-up or Ctrl-C of the GUI's terminal does not reach it; it
        // ends when its stdin closes.
        #[cfg(unix)]
        std::os::unix::process::CommandExt::process_group(&mut command, 0);
        let mut child = command
            .spawn()
            .map_err(|error| format!("cannot start {}: {error}", spec.server.display()))?;
        let stdout = child.stdout.take();
        let stderr = child.stderr.take().map(read_stderr);
        let mut host = Host {
            stdin: child.stdin.take(),
            child,
            socket: PathBuf::new(),
        };
        let ready = stdout
            .ok_or_else(|| "the host has no stdout".to_owned())
            .and_then(read_ready);
        match ready {
            Ok(socket) => {
                host.socket = socket;
                Ok(host)
            }
            Err(reason) => {
                // The kill ends the stderr pipe, so its reader gives what it has.
                host.kill();
                let server = spec.server.display();
                let diagnostics = stderr
                    .and_then(|rx| rx.recv_timeout(STDERR_WAIT).ok())
                    .filter(|text| !text.trim().is_empty());
                Err(match diagnostics {
                    Some(text) => format!("{server}: {reason}: {}", text.trim()),
                    None => format!("{server}: {reason}"),
                })
            }
        }
    }

    /// The process id of the host.
    pub fn id(&self) -> u32 {
        self.child.id()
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

/// Reads at most `STDERR_BYTES_MAX` bytes of `stderr` on a thread, up to its end, then closes the
/// pipe. Only a host that failed to start shows them; a host that started keeps the thread until
/// it exits or writes that much, and a later write gets a closed pipe, never a full one.
fn read_stderr(stderr: ChildStderr) -> Receiver<String> {
    let (tx, rx) = channel();
    let spawned = std::thread::Builder::new()
        .name("ymir-host-stderr".into())
        .spawn(move || {
            let mut bytes = Vec::new();
            // A read error keeps the bytes read before it.
            let _read = stderr.take(STDERR_BYTES_MAX).read_to_end(&mut bytes);
            // The receiver is gone once the host started: nothing waits for the bytes.
            let _sent = tx.send(String::from_utf8_lossy(&bytes).into_owned());
        });
    // With no thread, the sender is gone and the start-up error has no stderr.
    drop(spawned);
    rx
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::socket::tests::wake_channel;
    use crate::transport::{ConnectionState, Inbound, Transport};

    /// The environment of a test: `pairs`, and nothing else.
    pub(crate) fn env(
        pairs: &'static [(&'static str, &'static str)],
    ) -> impl Fn(&str) -> Option<String> {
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
        let build = Path::new("/repo/zig-out/bin");
        let path = env(&[("PATH", "/usr/bin::.:bin:/opt/bin")]);
        let only = |found: &'static str| move |candidate: &Path| candidate == Path::new(found);
        let resolve = |var: &dyn Fn(&str) -> Option<String>, found: &'static str| {
            resolve_server(var, Some(exe), build, only(found))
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
            resolve_server(&path, Some(exe), build, |_: &Path| true),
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
        // A relative PATH folder is never searched, even when it has a server.
        assert!(resolve(&path, "./ymir-server").is_err());
        assert!(resolve(&path, "bin/ymir-server").is_err());
        let error = resolve(&path, "none").unwrap_err();
        assert!(
            error.contains(
                "in /app/bin/ymir-server, /repo/zig-out/bin/ymir-server, \
                 /usr/bin/ymir-server, /opt/bin/ymir-server: set YMIR_SERVER"
            ),
            "{error}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn only_an_executable_file_is_a_server() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("ymir-exec-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join(SERVER_NAME);
        std::fs::write(&file, "").unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(!is_executable(&file));
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(is_executable(&file));
        assert!(!is_executable(&dir));
        let _gone = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_build_folder_is_the_zig_out_of_this_checkout() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        assert_eq!(
            build_server_dir().canonicalize().ok(),
            root.join("zig-out/bin").canonicalize().ok()
        );
        assert!(build_server_dir().ends_with("zig-out/bin"));
    }

    #[test]
    fn a_bad_mode_or_state_folder_is_the_disconnected_reason() {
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
        let state = reason(host_transport(env(&[]), None, cwd));
        assert!(state.contains("no state folder"), "{state}");
    }

    #[cfg(unix)]
    #[test]
    fn a_host_that_fails_to_start_shows_its_stderr() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("ymir-fail-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let server = dir.join(SERVER_NAME);
        std::fs::write(&server, "#!/bin/sh\necho 'bad state folder' >&2\nexit 3\n").unwrap();
        std::fs::set_permissions(&server, std::fs::Permissions::from_mode(0o755)).unwrap();
        let spec = HostSpec {
            server,
            state: dir.clone(),
            project: dir.clone(),
        };
        let error = Host::start(&spec).unwrap_err();
        assert!(
            error.contains("exited before its ready line: bad state folder"),
            "{error}"
        );
        let _gone = std::fs::remove_dir_all(&dir);
    }

    /// The spec of a private host from the real server of `zig build` (`gui_rs_test` installs it),
    /// with a new state folder named after `test`; `None` with a printed line when it is missing.
    fn real_spec(test: &str) -> Option<HostSpec> {
        let server = build_server_dir().join(SERVER_NAME);
        if !is_executable(&server) {
            eprintln!("skipped: no {} (run zig build)", server.display());
            return None;
        }
        let state = std::env::temp_dir().join(format!("ymir-host-{test}-{}", std::process::id()));
        std::fs::create_dir_all(&state).unwrap();
        Some(HostSpec {
            server,
            state,
            project: Path::new(env!("CARGO_MANIFEST_DIR")).to_path_buf(),
        })
    }

    /// The real server: a private host starts, answers `initialize`, and exits when its stdin
    /// closes.
    #[cfg(unix)]
    #[test]
    fn a_private_host_answers_and_exits_with_its_stdin() {
        use crate::client::Client;
        let Some(spec) = real_spec("stdin") else {
            return;
        };
        let mut host = Host::start(&spec).expect("a ready host");
        assert!(host.alive());
        let mut client = Client::new(SocketTransport::new(host.socket().to_path_buf()), None);
        let (wake, rx) = wake_channel();
        client.start(wake);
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
        let _gone = std::fs::remove_dir_all(&spec.state);
    }

    /// Sends `signal` to `pid` with kill(1); true when it went (`-0`: the process is there).
    #[cfg(unix)]
    fn signal(pid: u32, signal: &str) -> bool {
        Command::new("kill")
            .args([signal, &pid.to_string()])
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
    }

    /// Polls `transport` until its link `generation` is up; returns the pid of its host.
    #[cfg(unix)]
    fn host_of_link(transport: &mut SocketTransport, rx: &Receiver<()>, generation: u64) -> u32 {
        let up = Inbound::State(ConnectionState::Connected { generation });
        loop {
            rx.recv_timeout(Duration::from_secs(15))
                .expect("a wake in 15 s");
            while let Some(inbound) = transport.poll() {
                if inbound == up {
                    return transport.host_pid().expect("a host for the link");
                }
            }
        }
    }

    /// The real server through `SocketTransport::ephemeral`: the I/O thread starts a host, starts
    /// a new one after a kill, and the last one exits when the transport is dropped.
    #[cfg(unix)]
    #[test]
    fn an_ephemeral_transport_restarts_a_killed_host_and_ends_it_on_drop() {
        let Some(spec) = real_spec("restart") else {
            return;
        };
        let mut transport = SocketTransport::ephemeral(spec.clone());
        assert_eq!(transport.server(), Some(spec.server.as_path()));
        let (wake, rx) = wake_channel();
        transport.start(wake);
        let first = host_of_link(&mut transport, &rx, 1);
        assert!(signal(first, "-KILL"));
        let second = host_of_link(&mut transport, &rx, 2);
        assert_ne!(first, second);
        drop(transport);
        let gone = (0..500).any(|_| {
            std::thread::sleep(Duration::from_millis(20));
            !signal(second, "-0")
        });
        assert!(
            gone,
            "host {second} still runs after the transport was dropped"
        );
        let _gone = std::fs::remove_dir_all(&spec.state);
    }
}
