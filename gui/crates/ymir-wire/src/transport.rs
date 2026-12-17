//! The byte stream under the wire: lines split at LF, each at most `MESSAGE_BYTES_MAX` bytes, and
//! the channel a transport gives them back through.

use std::fmt;
use std::sync::Arc;

use crate::jsonrpc::{EncodeError, MESSAGE_BYTES_MAX};

/// Called from a transport's I/O thread when `Transport::poll` has something new. Rune's `Waker`
/// is this type.
pub type Wake = Arc<dyn Fn() + Send + Sync>;

/// The state of the link to the host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ConnectionState {
    Connecting,
    /// A link is up; `generation` counts the links of the transport, and a send goes on the link
    /// of the last `Connected` that `Transport::poll` gave.
    Connected {
        generation: u64,
    },
    Disconnected {
        reason: String,
    },
}

/// What a transport gives back: a change of its state or one line from the host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Inbound {
    State(ConnectionState),
    /// One complete line, without its LF.
    Line(String),
}

/// A bidirectional line channel to a host. No method blocks.
pub trait Transport {
    /// Starts the I/O; `wake` is called when `poll` has something new. A transport with no I/O
    /// of its own ignores it.
    fn start(&mut self, _wake: Wake) {}
    /// Sends one encoded message line (with its LF).
    fn send_line(&mut self, line: &str) -> Result<(), TransportError>;
    /// The next state change or line, or `None` when nothing waits.
    fn poll(&mut self) -> Option<Inbound>;
    /// The host answered `initialize` on the current link. A transport that connects again uses
    /// it to reset its backoff.
    fn attached(&mut self) {}
    /// The server binary that this transport starts its host from, for the status line.
    fn server(&self) -> Option<&std::path::Path> {
        None
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum FrameError {
    /// No LF within `MESSAGE_BYTES_MAX` bytes; the line is dropped up to its LF.
    TooLong {
        bytes: usize,
    },
    NotUtf8,
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FrameError::TooLong { bytes } => {
                write!(
                    f,
                    "a line of {bytes} bytes is over the limit of {MESSAGE_BYTES_MAX}"
                )
            }
            FrameError::NotUtf8 => f.write_str("a line is not UTF-8"),
        }
    }
}

impl std::error::Error for FrameError {}

#[derive(Debug)]
pub enum TransportError {
    Closed,
    /// The link is not up, or the handshake has not finished.
    NotConnected,
    Frame(FrameError),
    Encode(EncodeError),
}

impl fmt::Display for TransportError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            TransportError::Closed => f.write_str("the host closed the connection"),
            TransportError::NotConnected => f.write_str("not connected to the host"),
            TransportError::Frame(error) => write!(f, "framing: {error}"),
            TransportError::Encode(error) => write!(f, "{error}"),
        }
    }
}

impl std::error::Error for TransportError {}

impl From<FrameError> for TransportError {
    fn from(error: FrameError) -> TransportError {
        TransportError::Frame(error)
    }
}

impl From<EncodeError> for TransportError {
    fn from(error: EncodeError) -> TransportError {
        TransportError::Encode(error)
    }
}

/// Collects bytes as they come and gives back whole lines.
#[derive(Debug, Default)]
pub struct LineReader {
    buffer: Vec<u8>,
    /// Bytes of `buffer` already searched for an LF.
    scanned: usize,
    /// The bytes of an overlong line are dropped until its LF.
    discarding: bool,
}

impl LineReader {
    pub fn new() -> LineReader {
        LineReader::default()
    }

    pub fn push(&mut self, bytes: &[u8]) {
        self.buffer.extend_from_slice(bytes);
    }

    /// The next complete line without its LF, or `None` until one has arrived. An overlong line
    /// is an error once, and its bytes up to the next LF are dropped.
    pub fn next_line(&mut self) -> Result<Option<String>, FrameError> {
        let Some(found) = self.buffer[self.scanned..]
            .iter()
            .position(|&byte| byte == b'\n')
        else {
            if self.discarding {
                self.buffer.clear();
                self.scanned = 0;
                return Ok(None);
            }
            self.scanned = self.buffer.len();
            if self.buffer.len() > MESSAGE_BYTES_MAX {
                let bytes = self.buffer.len();
                self.buffer.clear();
                self.scanned = 0;
                self.discarding = true;
                return Err(FrameError::TooLong { bytes });
            }
            return Ok(None);
        };
        let end = self.scanned + found;
        let mut line: Vec<u8> = self.buffer.drain(..=end).collect();
        self.scanned = 0;
        line.pop();
        if self.discarding {
            self.discarding = false;
            return self.next_line();
        }
        if line.len() > MESSAGE_BYTES_MAX {
            return Err(FrameError::TooLong { bytes: line.len() });
        }
        String::from_utf8(line)
            .map(Some)
            .map_err(|_| FrameError::NotUtf8)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_split_across_pushes_come_out_whole() {
        let mut reader = LineReader::new();
        reader.push(b"{\"a\"");
        assert_eq!(reader.next_line(), Ok(None));
        reader.push(b":1}\n{\"b\":2}\n{\"c\"");
        assert_eq!(reader.next_line(), Ok(Some("{\"a\":1}".into())));
        assert_eq!(reader.next_line(), Ok(Some("{\"b\":2}".into())));
        assert_eq!(reader.next_line(), Ok(None));
        reader.push(b":3}\n");
        assert_eq!(reader.next_line(), Ok(Some("{\"c\":3}".into())));
    }

    #[test]
    fn a_line_over_the_limit_is_dropped_and_the_next_one_reads() {
        let mut reader = LineReader::new();
        reader.push(&vec![b'x'; MESSAGE_BYTES_MAX + 1]);
        assert_eq!(
            reader.next_line(),
            Err(FrameError::TooLong {
                bytes: MESSAGE_BYTES_MAX + 1
            })
        );
        // The bytes up to the next LF are the end of that line.
        reader.push(b"tail\nok\n");
        assert_eq!(reader.next_line(), Ok(Some("ok".into())));
    }

    #[test]
    fn the_rest_of_an_overlong_line_is_dropped_up_to_its_lf() {
        let mut reader = LineReader::new();
        reader.push(&vec![b'x'; MESSAGE_BYTES_MAX + 1]);
        assert!(matches!(
            reader.next_line(),
            Err(FrameError::TooLong { .. })
        ));
        reader.push(b"still the long line");
        assert_eq!(reader.next_line(), Ok(None));
        reader.push(b" and its end\n{\"next\":1}\n");
        assert_eq!(reader.next_line(), Ok(Some("{\"next\":1}".into())));
        assert_eq!(reader.next_line(), Ok(None));
    }

    #[test]
    fn an_overlong_line_with_its_lf_is_one_error() {
        let mut reader = LineReader::new();
        let mut bytes = vec![b'y'; MESSAGE_BYTES_MAX + 1];
        bytes.extend_from_slice(b"\nok\n");
        reader.push(&bytes);
        assert_eq!(
            reader.next_line(),
            Err(FrameError::TooLong {
                bytes: MESSAGE_BYTES_MAX + 1
            })
        );
        assert_eq!(reader.next_line(), Ok(Some("ok".into())));
    }

    #[test]
    fn a_line_that_is_not_utf8_is_an_error() {
        let mut reader = LineReader::new();
        reader.push(&[0xff, 0xfe, b'\n']);
        assert_eq!(reader.next_line(), Err(FrameError::NotUtf8));
    }
}
