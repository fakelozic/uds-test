use std::fs;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixListener;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let socket_path = "/tmp/rust_engine.sock";

    // Delete old socket file if it exists
    let _ = fs::remove_file(socket_path);

    // Bind to Linux Unix Domain Socket
    let listener = UnixListener::bind(socket_path)?;
    println!("🚀 Rust Engine listening on UDS: {}", socket_path);

    loop {
        let (mut socket, _) = listener.accept().await?;

        tokio::spawn(async move {
            let mut buffer = [0u8; 1024];

            // Read request bytes sent by Go
            if let Ok(bytes_read) = socket.read(&mut buffer).await {
                if bytes_read == 0 {
                    return;
                }

                let input_data = String::from_utf8_lossy(&buffer[..bytes_read]);

                // Perform ultra-fast Rust computation!
                let response = format!("RUST_PROCESSED: [{}]", input_data.to_uppercase());

                // Write response bytes back to Go
                let _ = socket.write_all(response.as_bytes()).await;
            }
        });
    }
}
