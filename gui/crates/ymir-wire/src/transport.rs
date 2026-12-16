//! The byte stream under the wire: lines split at LF, each at most `MESSAGE_BYTES_MAX` bytes.

use std::fmt;

use crate::jsonrpc::{EncodeError, MESSAGE_BYTES_MAX};

/// A bidirectional line channel to a host. `poll_line` never blocks: `Ok(None)` means no
/// complete line yet.
pub trait Transport {
    /// Sends one encoded message line (with its LF).
    fn send_line(&mut self, line: &str) -> Result<(), TransportError>;
    /// The next complete line from the host, without its LF.
    fn poll_line(&mut self) -> Result<Option<String>, TransportError>;
}

#[derive(Debug, PartialEq, Eq)]
pub enum FrameError {
    /// No LF within `MESSAGE_BYTES_MAX` bytes; the buffered bytes are dropped.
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
    Frame(FrameError),
    Encode(EncodeError),
}

impl fmt::Display for TransportError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            TransportError::Closed => f.write_str("the host closed the connection"),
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
}

impl LineReader {
    pub fn new() -> LineReader {
        LineReader::default()
    }

    pub fn push(&mut self, bytes: &[u8]) {
        self.buffer.extend_from_slice(bytes);
    }

    /// The next complete line without its LF, or `None` until one has arrived.
    pub fn next_line(&mut self) -> Result<Option<String>, FrameError> {
        let Some(found) = self.buffer[self.scanned..]
            .iter()
            .position(|&byte| byte == b'\n')
        else {
            self.scanned = self.buffer.len();
            if self.buffer.len() > MESSAGE_BYTES_MAX {
                return Err(self.drop_line(self.buffer.len()));
            }
            return Ok(None);
        };
        let end = self.scanned + found;
        if end > MESSAGE_BYTES_MAX {
            return Err(self.drop_line(end + 1));
        }
        let mut line: Vec<u8> = self.buffer.drain(..=end).collect();
        self.scanned = 0;
        line.pop();
        String::from_utf8(line)
            .map(Some)
            .map_err(|_| FrameError::NotUtf8)
    }

    fn drop_line(&mut self, count: usize) -> FrameError {
        self.buffer.drain(..count);
        self.scanned = 0;
        FrameError::TooLong { bytes: count }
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
        reader.push(b"ok\n");
        assert_eq!(reader.next_line(), Ok(Some("ok".into())));
    }

    #[test]
    fn a_line_that_is_not_utf8_is_an_error() {
        let mut reader = LineReader::new();
        reader.push(&[0xff, 0xfe, b'\n']);
        assert_eq!(reader.next_line(), Err(FrameError::NotUtf8));
    }
}
