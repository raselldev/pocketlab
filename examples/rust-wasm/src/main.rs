//! Pocket Server WASM function in Rust (WASI preview 1, CGI style).
//!
//! Build: rustup target add wasm32-wasip1 && cargo build --release --target wasm32-wasip1
//! Deploy target/wasm32-wasip1/release/pocket-rust-example.wasm as main.wasm with manifest.json.

use std::env;
use std::io::{self, Read, Write};

fn main() {
    let method = env::var("REQUEST_METHOD").unwrap_or_default();
    let path = env::var("PATH_INFO").unwrap_or_default();
    let mut body = String::new();
    io::stdin().read_to_string(&mut body).ok();

    let json = format!(
        "{{\"runtime\":\"rust/wasip1\",\"method\":{:?},\"path\":{:?},\"body\":{:?}}}",
        method, path, body
    );
    let mut out = io::stdout().lock();
    write!(out, "Content-Type: application/json\r\n\r\n{}", json).unwrap();
}
