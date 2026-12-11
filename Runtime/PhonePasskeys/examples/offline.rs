//! A separate, non-shipping binary for cross-process WebKit tests. No radio, no network.
#[path = "../src/ceremony.rs"]
mod ceremony;
#[path = "../src/fixture.rs"]
mod fixture;
use p256::ecdsa::SigningKey;
use serde_json::json;
use std::io::{self, BufRead, Write};
use webauthn_authenticator_rs::cable::fixture_roundtrip;
fn main() {
    let mut lines = io::stdin().lock().lines();
    let request = ceremony::Ceremony::parse(&lines.next().unwrap().unwrap()).unwrap();
    assert!(matches!(
        request.rp.as_str(),
        "login.example.org" | "account.example.net"
    ));
    println!(
        "{}",
        json!({"kind":"ready","rp":request.rp,"create":request.create})
    );
    io::stdout().flush().unwrap();
    assert_eq!(lines.next().unwrap().unwrap(), "continue");
    // Fixed disposable test key lets two different child processes play the same phone.
    let key =
        SigningKey::from_slice(&[if request.rp.ends_with(".org") { 1 } else { 2 }; 32]).unwrap();
    let response = fixture::reply(&request, &key);
    let qr = fixture_roundtrip(&request.command, &response).unwrap();
    println!("{}", json!({"kind":"qr","value":qr}));
    println!("{}", json!({"kind":"waiting"}));
    println!(
        "{}",
        json!({"kind":"result","credential":request.response(&response).unwrap()})
    );
}
