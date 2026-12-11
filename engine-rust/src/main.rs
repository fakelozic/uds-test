//! Rust engine: a Unix domain socket server.
//!
//! Each message is a 4-byte little-endian length followed by that many bytes.
//! The reply is framed the same way and holds `PROCESSED: [<UPPERCASED>] <16-hex work hash>`.
//! A connection stays open for any number of messages.

use std::{env, fs, io};
use tokio::io::{AsyncReadExt, AsyncWriteExt, BufReader, BufWriter};
use tokio::net::{UnixListener, UnixStream};

const DEFAULT_SOCKET_PATH: &str = "/tmp/rust_engine.sock";

/// Largest request the engine accepts. Bigger frames close the connection.
const MAX_PAYLOAD: usize = 64 * 1024;

const REPLY_PREFIX: &[u8] = b"PROCESSED: [";
/// Followed by 16 hex digits of the work hash.
const REPLY_SUFFIX: &[u8] = b"] ";

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let socket_path = env::args()
        .nth(1)
        .unwrap_or_else(|| DEFAULT_SOCKET_PATH.to_string());

    // Remove a socket file left over from an earlier run.
    match fs::remove_file(&socket_path) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e.into()),
        _ => {}
    }

    let listener = UnixListener::bind(&socket_path)?;
    println!("Rust engine listening on UDS: {socket_path}");

    loop {
        let (socket, _) = listener.accept().await?;
        tokio::spawn(async move {
            if let Err(e) = serve_connection(socket).await {
                eprintln!("connection closed: {e}");
            }
        });
    }
}

async fn serve_connection(socket: UnixStream) -> io::Result<()> {
    let (read_half, write_half) = socket.into_split();
    let mut reader = BufReader::with_capacity(MAX_PAYLOAD + 4, read_half);
    let mut writer = BufWriter::with_capacity(MAX_PAYLOAD + 64, write_half);
    let mut payload = Vec::with_capacity(MAX_PAYLOAD);

    loop {
        let len = match reader.read_u32_le().await {
            Ok(len) => len as usize,
            // The client hung up between messages: the normal way a connection ends.
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(e) => return Err(e),
        };
        if len > MAX_PAYLOAD {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("payload of {len} bytes is over the {MAX_PAYLOAD}-byte limit"),
            ));
        }

        payload.resize(len, 0);
        reader.read_exact(&mut payload).await?;
        let hex = engine_rust::hex16(engine_rust::work_hash(&payload));
        payload.make_ascii_uppercase();

        let reply_len = REPLY_PREFIX.len() + payload.len() + REPLY_SUFFIX.len() + hex.len();
        writer.write_u32_le(reply_len as u32).await?;
        writer.write_all(REPLY_PREFIX).await?;
        writer.write_all(&payload).await?;
        writer.write_all(REPLY_SUFFIX).await?;
        writer.write_all(&hex).await?;
        writer.flush().await?;
    }
}
