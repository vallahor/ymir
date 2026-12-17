//! The transport to a running host: its socket path, and a background thread that connects,
//! reads and writes lines, and connects again with backoff when the link ends. The UI thread only
//! sends and polls channels; the thread calls the `Wake` when it has something.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::Duration;

use crate::host::{Host, HostSpec};
use crate::transport::{ConnectionState, Inbound, Transport, TransportError, Wake};

pub const STATE_ENV: &str = "YMIR_STATE_DIR";
pub const BACKOFF_FIRST: Duration = Duration::from_millis(100);
pub const BACKOFF_MAX: Duration = Duration::from_millis(2000);

/// The state folder: `YMIR_STATE_DIR`, else `~/.ymir` (macOS, Linux) or `%LOCALAPPDATA%\ymir`
/// (Windows). `var` reads the environment.
pub fn state_dir(var: impl Fn(&str) -> Option<String>) -> Option<PathBuf> {
    let nonempty = |name: &str| var(name).filter(|value| !value.is_empty());
    Some(match nonempty(STATE_ENV) {
        Some(state) => PathBuf::from(state),
        None if cfg!(windows) => PathBuf::from(nonempty("LOCALAPPDATA")?).join("ymir"),
        None => PathBuf::from(nonempty("HOME")?).join(".ymir"),
    })
}

/// The shared host socket of the state folder `state`: `STATE/run/host/server.sock`.
pub fn shared_socket(state: &Path) -> PathBuf {
    state.join("run").join("host").join("server.sock")
}

/// The shared host socket of the state layout (`state_dir`).
pub fn default_socket_path(var: impl Fn(&str) -> Option<String>) -> Option<PathBuf> {
    state_dir(var).map(|state| shared_socket(&state))
}

/// The next wait after `wait`: doubled, at most `BACKOFF_MAX`.
pub fn next_backoff(wait: Duration) -> Duration {
    (wait * 2).min(BACKOFF_MAX)
}

/// One line for the writer, tagged with the link it was sent on: a line of an ended link is
/// dropped, never written to the next one before its handshake.
type Outbound = (u64, String);

pub struct SocketTransport {
    path: PathBuf,
    outbound: Sender<Outbound>,
    /// Taken by `start`.
    outbound_rx: Option<Receiver<Outbound>>,
    inbound: Option<Receiver<Inbound>>,
    link: Arc<Link>,
    /// The generation of the last `Connected` that `poll` gave: the link the UI knows of.
    delivered: u64,
    /// Why this transport cannot connect; `start` reports it.
    unavailable: Option<String>,
    /// The private host the I/O thread starts; `None` connects to `path`.
    host: Option<HostSpec>,
}

/// What the UI thread and the I/O thread share about the current link.
#[derive(Debug, Default)]
struct Link {
    /// Counts the links; the current one's number.
    generation: AtomicU64,
    connected: AtomicBool,
    /// The host answered `initialize` on the current link: the link proved the host works.
    attached: AtomicBool,
    /// The process id of the last private host the I/O thread started; 0 before the first.
    host_pid: AtomicU32,
}

impl SocketTransport {
    pub fn new(path: PathBuf) -> SocketTransport {
        let (outbound, outbound_rx) = channel();
        SocketTransport {
            path,
            outbound,
            outbound_rx: Some(outbound_rx),
            inbound: None,
            link: Arc::new(Link::default()),
            delivered: 0,
            unavailable: None,
            host: None,
        }
    }

    /// A transport with no socket path: `start` reports `reason` as `Disconnected`.
    pub fn unavailable(reason: String) -> SocketTransport {
        SocketTransport {
            unavailable: Some(reason),
            ..SocketTransport::new(PathBuf::new())
        }
    }

    /// A transport whose I/O thread starts a private host from `spec`, connects to the socket of
    /// its ready line, and starts a new host when that one has ended.
    pub fn ephemeral(spec: HostSpec) -> SocketTransport {
        SocketTransport {
            host: Some(spec),
            ..SocketTransport::new(PathBuf::new())
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The process id of the last private host the I/O thread started.
    pub fn host_pid(&self) -> Option<u32> {
        Some(self.link.host_pid.load(Ordering::Acquire)).filter(|&pid| pid != 0)
    }

    /// Gives `reason` as the only state `poll` reads: no I/O thread runs.
    fn report(&mut self, reason: String, wake: &Wake) {
        let (tx, rx) = channel();
        // The receiver is alive: it is stored on the next line.
        let _sent = tx.send(Inbound::State(ConnectionState::Disconnected { reason }));
        self.inbound = Some(rx);
        wake();
    }
}

impl Transport for SocketTransport {
    fn start(&mut self, wake: Wake) {
        if let Some(reason) = self.unavailable.take() {
            self.report(reason, &wake);
            return;
        }
        let Some(outbound) = self.outbound_rx.take() else {
            return;
        };
        let (inbound_tx, inbound) = channel();
        self.inbound = Some(inbound);
        let io = Io {
            path: self.path.clone(),
            spec: self.host.clone(),
            host: None,
            inbound: inbound_tx,
            outbound,
            wake: Arc::clone(&wake),
            link: Arc::clone(&self.link),
        };
        let spawned = std::thread::Builder::new()
            .name("ymir-wire".into())
            .spawn(move || io.run());
        if let Err(error) = spawned {
            self.report(format!("cannot start the I/O thread: {error}"), &wake);
        }
    }

    /// Tags `line` with the link the UI last saw connect. A line for a link that has already
    /// ended (the UI has not yet read its `Disconnected`) is dropped: it never reaches a newer link.
    fn send_line(&mut self, line: &str) -> Result<(), TransportError> {
        if !self.link.connected.load(Ordering::Acquire) {
            return Err(TransportError::NotConnected);
        }
        if self.delivered != self.link.generation.load(Ordering::Acquire) {
            return Ok(());
        }
        self.outbound
            .send((self.delivered, line.to_owned()))
            .map_err(|_| TransportError::Closed)
    }

    /// Marks the link the UI knows of as attached, when it is still the current one.
    fn attached(&mut self) {
        if self.link.connected.load(Ordering::Acquire)
            && self.delivered == self.link.generation.load(Ordering::Acquire)
        {
            self.link.attached.store(true, Ordering::Release);
        }
    }

    fn server(&self) -> Option<&Path> {
        self.host.as_ref().map(|spec| spec.server.as_path())
    }

    fn poll(&mut self) -> Option<Inbound> {
        let inbound = self.inbound.as_ref()?.try_recv().ok()?;
        if let Inbound::State(ConnectionState::Connected { generation }) = inbound {
            self.delivered = generation;
        }
        Some(inbound)
    }
}

/// The I/O thread's half. It owns the private host: the host ends when the thread does.
struct Io {
    path: PathBuf,
    spec: Option<HostSpec>,
    host: Option<Host>,
    inbound: Sender<Inbound>,
    outbound: Receiver<Outbound>,
    wake: Wake,
    link: Arc<Link>,
}

impl Io {
    /// Gives `inbound` to the UI thread; false when the UI side is gone.
    fn emit(&self, inbound: Inbound) -> bool {
        let sent = self.inbound.send(inbound).is_ok();
        (self.wake)();
        sent
    }

    /// Starts the private host when there is none that runs, and connects to its socket.
    fn start_host(&mut self) -> Result<(), String> {
        let Some(spec) = &self.spec else {
            return Ok(());
        };
        if self.host.as_mut().is_some_and(Host::alive) {
            return Ok(());
        }
        self.host = None;
        let host = Host::start(spec)?;
        self.link.host_pid.store(host.id(), Ordering::Release);
        self.path = host.socket().to_path_buf();
        self.host = Some(host);
        Ok(())
    }

    fn run(mut self) {
        let mut wait = BACKOFF_FIRST;
        loop {
            if !self.emit(Inbound::State(ConnectionState::Connecting)) {
                return;
            }
            let reason = match self.start_host().and_then(|()| self.connect()) {
                Ok(Ended::Dropped) => return,
                Ok(Ended::Lost(reason)) | Err(reason) => reason,
            };
            // Only a link whose `initialize` got its reply resets the backoff: a host that fails
            // on accept or on `initialize` is started again ever more slowly.
            if self.link.attached.swap(false, Ordering::AcqRel) {
                wait = BACKOFF_FIRST;
            }
            if !self.emit(Inbound::State(ConnectionState::Disconnected { reason })) {
                return;
            }
            std::thread::sleep(wait);
            wait = next_backoff(wait);
        }
    }
}

/// How a link that was up ended.
enum Ended {
    /// The UI side dropped the transport.
    Dropped,
    Lost(String),
}

#[cfg(unix)]
mod link {
    use std::io::{Read, Write};
    use std::net::Shutdown;
    use std::os::unix::net::UnixStream;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::mpsc::RecvTimeoutError;
    use std::time::Duration;

    use super::{Ended, Io};
    use crate::transport::{ConnectionState, Inbound, LineReader};

    /// How often the writer looks whether the reader saw the link end.
    const WRITER_TICK: Duration = Duration::from_millis(100);
    const READ_BYTES: usize = 64 * 1024;

    impl Io {
        /// Connects and serves one link until it ends. `Err` is a connect that failed.
        pub(super) fn connect(&self) -> Result<Ended, String> {
            let stream = UnixStream::connect(&self.path)
                .map_err(|error| format!("{}: {error}", self.path.display()))?;
            let reader = stream
                .try_clone()
                .map_err(|error| format!("cannot share the socket: {error}"))?;
            let generation = self.link.generation.fetch_add(1, Ordering::AcqRel) + 1;
            self.link.connected.store(true, Ordering::Release);
            if !self.emit(Inbound::State(ConnectionState::Connected { generation })) {
                self.link.connected.store(false, Ordering::Release);
                return Ok(Ended::Dropped);
            }
            let ended = Arc::new(AtomicBool::new(false));
            let reading = {
                let inbound = self.inbound.clone();
                let wake = Arc::clone(&self.wake);
                let ended = Arc::clone(&ended);
                std::thread::Builder::new()
                    .name("ymir-wire-read".into())
                    .spawn(move || {
                        let reason = read_lines(reader, &inbound, &wake);
                        ended.store(true, Ordering::Release);
                        wake();
                        reason
                    })
            };
            let reading = match reading {
                Ok(handle) => handle,
                Err(error) => {
                    self.link.connected.store(false, Ordering::Release);
                    return Ok(Ended::Lost(format!("cannot start the reader: {error}")));
                }
            };
            let outcome = self.write_lines(&stream, generation, &ended);
            self.link.connected.store(false, Ordering::Release);
            // Ends the reader's blocking read; an error means the link is already down.
            let _closed = stream.shutdown(Shutdown::Both);
            let read_reason = reading
                .join()
                .unwrap_or_else(|_| "the reader stopped".to_owned());
            Ok(match outcome {
                Some(ended) => ended,
                None => Ended::Lost(read_reason),
            })
        }

        /// Writes the UI's lines until the reader sees the end (`None`) or a write fails.
        fn write_lines(
            &self,
            mut stream: &UnixStream,
            generation: u64,
            ended: &AtomicBool,
        ) -> Option<Ended> {
            while !ended.load(Ordering::Acquire) {
                match self.outbound.recv_timeout(WRITER_TICK) {
                    Ok((sent_on, line)) if sent_on == generation => {
                        if let Err(error) = stream.write_all(line.as_bytes()) {
                            return Some(Ended::Lost(format!("write: {error}")));
                        }
                    }
                    Ok(_) | Err(RecvTimeoutError::Timeout) => {}
                    Err(RecvTimeoutError::Disconnected) => return Some(Ended::Dropped),
                }
            }
            None
        }
    }

    /// Reads lines until the link ends; returns why it ended.
    fn read_lines(
        mut stream: UnixStream,
        inbound: &std::sync::mpsc::Sender<Inbound>,
        wake: &crate::transport::Wake,
    ) -> String {
        let mut lines = LineReader::new();
        let mut buffer = vec![0u8; READ_BYTES];
        loop {
            let count = match stream.read(&mut buffer) {
                Ok(0) => return "the host closed the connection".to_owned(),
                Ok(count) => count,
                Err(error) => return format!("read: {error}"),
            };
            lines.push(&buffer[..count]);
            let mut any = false;
            loop {
                match lines.next_line() {
                    Ok(Some(line)) => {
                        if inbound.send(Inbound::Line(line)).is_err() {
                            return "the client is gone".to_owned();
                        }
                        any = true;
                    }
                    Ok(None) => break,
                    // A line too long or not UTF-8 is dropped; the next one reads.
                    Err(_) => {}
                }
            }
            if any {
                wake();
            }
        }
    }
}

#[cfg(not(unix))]
mod link {
    use super::{Ended, Io};

    impl Io {
        pub(super) fn connect(&self) -> Result<Ended, String> {
            Err(format!(
                "{}: this build connects over unix sockets only",
                self.path.display()
            ))
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::host::tests::env;

    #[test]
    fn the_socket_path_follows_the_state_folder() {
        assert_eq!(default_socket_path(env(&[])), None);
        if cfg!(unix) {
            assert_eq!(
                default_socket_path(env(&[("HOME", "/home/u")])),
                Some(PathBuf::from("/home/u/.ymir/run/host/server.sock"))
            );
            assert_eq!(
                default_socket_path(env(&[("HOME", "/home/u"), (STATE_ENV, "/s")])),
                Some(PathBuf::from("/s/run/host/server.sock"))
            );
            assert_eq!(
                default_socket_path(env(&[("HOME", "/home/u"), (STATE_ENV, "")])),
                Some(PathBuf::from("/home/u/.ymir/run/host/server.sock"))
            );
        }
    }

    #[test]
    fn the_backoff_doubles_up_to_its_limit() {
        assert_eq!(next_backoff(BACKOFF_FIRST), Duration::from_millis(200));
        assert_eq!(next_backoff(Duration::from_millis(1500)), BACKOFF_MAX);
        assert_eq!(next_backoff(BACKOFF_MAX), BACKOFF_MAX);
    }

    /// A wake that sends on the returned channel, for a test that waits on the I/O thread.
    pub(crate) fn wake_channel() -> (Wake, Receiver<()>) {
        let (tx, rx) = channel::<()>();
        let tx = std::sync::Mutex::new(tx);
        let wake: Wake = Arc::new(move || {
            let _sent = tx.lock().map(|tx| tx.send(()));
        });
        (wake, rx)
    }

    #[test]
    fn a_late_pump_initializes_once_on_the_newest_link() {
        use crate::client::Client;
        use crate::jsonrpc::decode_request;
        use crate::types::Method;
        // The I/O thread connected twice before the UI pumped: link 2 is live.
        let mut transport = SocketTransport::new(PathBuf::from("unused.sock"));
        let outbound = transport.outbound_rx.take().expect("the writer's end");
        let (inbound_tx, inbound) = channel();
        transport.inbound = Some(inbound);
        transport.link.generation.store(2, Ordering::Release);
        transport.link.connected.store(true, Ordering::Release);
        for state in [
            ConnectionState::Connected { generation: 1 },
            ConnectionState::Disconnected {
                reason: "lost".into(),
            },
            ConnectionState::Connecting,
            ConnectionState::Connected { generation: 2 },
        ] {
            inbound_tx.send(Inbound::State(state)).unwrap();
        }
        let mut client = Client::new(transport, None);
        client.pump();
        let sent: Vec<Outbound> = outbound.try_iter().collect();
        assert_eq!(sent.len(), 1, "sent: {sent:?}");
        assert_eq!(sent[0].0, 2);
        let initialize = decode_request(sent[0].1.trim_end()).unwrap();
        assert_eq!(initialize.method, Method::Initialize);

        let reply = format!(
            "{{\"jsonrpc\":\"2.0\",\"id\":{},\"result\":{{\"protocol_version\":1}}}}",
            initialize.id
        );
        inbound_tx.send(Inbound::Line(reply)).unwrap();
        client.pump();
        assert!(client.ready());
        assert_eq!(client.error(), None);
        let after: Vec<Outbound> = outbound.try_iter().collect();
        assert!(!after.is_empty());
        assert!(
            after.iter().all(|(generation, line)| *generation == 2
                && !line.contains("\"method\":\"initialize\""))
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_missing_socket_reports_disconnected_and_no_send_goes() {
        use std::sync::mpsc::RecvTimeoutError;
        let dir = std::env::temp_dir().join(format!("ymir-wire-test-{}", std::process::id()));
        let mut transport = SocketTransport::new(dir.join("none.sock"));
        let (wake, rx) = wake_channel();
        transport.start(wake);
        let mut states = Vec::new();
        while states.len() < 2 {
            match rx.recv_timeout(Duration::from_secs(5)) {
                Ok(()) => {
                    while let Some(Inbound::State(state)) = transport.poll() {
                        states.push(state);
                    }
                }
                Err(RecvTimeoutError::Timeout) => panic!("no state in 5s"),
                Err(RecvTimeoutError::Disconnected) => break,
            }
        }
        assert_eq!(states[0], ConnectionState::Connecting);
        assert!(matches!(states[1], ConnectionState::Disconnected { .. }));
        assert!(matches!(
            transport.send_line("{}\n"),
            Err(TransportError::NotConnected)
        ));
    }

    #[test]
    fn a_transport_with_no_path_says_why() {
        let mut transport = SocketTransport::unavailable("no state folder".into());
        let (wake, rx) = wake_channel();
        transport.start(wake);
        assert_eq!(rx.try_recv(), Ok(()));
        assert_eq!(
            transport.poll(),
            Some(Inbound::State(ConnectionState::Disconnected {
                reason: "no state folder".into()
            }))
        );
    }

    #[cfg(unix)]
    #[test]
    fn lines_go_both_ways_over_a_socket() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixListener;
        let dir = std::env::temp_dir().join(format!("ymir-wire-sock-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("h.sock");
        let _gone = std::fs::remove_file(&path);
        let listener = UnixListener::bind(&path).unwrap();
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            (&stream)
                .write_all(b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n")
                .unwrap();
            line
        });
        let mut transport = SocketTransport::new(path.clone());
        let (wake, rx) = wake_channel();
        transport.start(wake);
        let mut got = Vec::new();
        let mut sent = false;
        while !got.iter().any(|i| matches!(i, Inbound::Line(_))) {
            rx.recv_timeout(Duration::from_secs(5))
                .expect("a wake in 5s");
            while let Some(inbound) = transport.poll() {
                if matches!(inbound, Inbound::State(ConnectionState::Connected { .. })) && !sent {
                    transport.send_line("{\"ping\":1}\n").unwrap();
                    sent = true;
                }
                got.push(inbound);
            }
        }
        assert_eq!(server.join().unwrap(), "{\"ping\":1}\n");
        assert!(got.contains(&Inbound::Line(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}".into()
        )));
        let _gone = std::fs::remove_file(&path);
    }
}
