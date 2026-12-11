//! Rust engine without tokio: blocking std sockets, one thread per connection
//! (the same model as the Zig engine). Same protocol as `main.rs`:
//! a 4-byte little-endian length, then the bytes; replies are
//! `PROCESSED: [<UPPERCASED>] <16-hex work hash>` framed the same way.

use std::io::{self, BufReader, BufWriter, Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::{env, fs, thread};

const DEFAULT_SOCKET_PATH: &str = "/tmp/rust_std_engine.sock";

/// Largest request the engine accepts. Bigger frames close the connection.
const MAX_PAYLOAD: usize = 64 * 1024;

const REPLY_PREFIX: &[u8] = b"PROCESSED: [";
/// Followed by 16 hex digits of the work hash.
const REPLY_SUFFIX: &[u8] = b"] ";

fn main() -> io::Result<()> {
    let socket_path = env::args()
        .nth(1)
        .unwrap_or_else(|| DEFAULT_SOCKET_PATH.to_string());

    // Remove a socket file left over from an earlier run.
    match fs::remove_file(&socket_path) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
        _ => {}
    }

    let listener = UnixListener::bind(&socket_path)?;
    println!("Rust std engine listening on UDS: {socket_path}");

    for stream in listener.incoming() {
        match stream {
            Ok(stream) => {
                thread::spawn(move || {
                    if let Err(e) = serve_connection(stream) {
                        eprintln!("connection closed: {e}");
                    }
                });
            }
            Err(e) => eprintln!("accept failed: {e}"),
        }
    }
    Ok(())
}

fn serve_connection(stream: UnixStream) -> io::Result<()> {
    let mut reader = BufReader::with_capacity(MAX_PAYLOAD + 4, stream.try_clone()?);
    let mut writer = BufWriter::with_capacity(MAX_PAYLOAD + 64, stream);
    let mut payload = Vec::with_capacity(MAX_PAYLOAD);

    loop {
        let mut header = [0u8; 4];
        match reader.read_exact(&mut header) {
            Ok(()) => {}
            // The client hung up between messages: the normal way a connection ends.
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(e) => return Err(e),
        }
        let len = u32::from_le_bytes(header) as usize;
        if len > MAX_PAYLOAD {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("payload of {len} bytes is over the {MAX_PAYLOAD}-byte limit"),
            ));
        }

        payload.resize(len, 0);
        reader.read_exact(&mut payload)?;
        let hex = engine_rust::hex16(engine_rust::work_hash(&payload));
        payload.make_ascii_uppercase();

        let reply_len = REPLY_PREFIX.len() + payload.len() + REPLY_SUFFIX.len() + hex.len();
        writer.write_all(&(reply_len as u32).to_le_bytes())?;
        writer.write_all(REPLY_PREFIX)?;
        writer.write_all(&payload)?;
        writer.write_all(REPLY_SUFFIX)?;
        writer.write_all(&hex)?;
        writer.flush()?;
    }
}
