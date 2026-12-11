mod ceremony;
#[cfg(test)]
mod fixture;
use ceremony::Ceremony;
use serde_json::{Value, json};
use std::{
    io::{self, BufRead, Read, Write},
    time::Duration,
};
use webauthn_authenticator_rs::{
    cable::connect_cable_authenticator,
    error::{CtapError, WebauthnCError},
    types::{CableRequestType, CableState, EnrollSampleStatus},
    ui::UiCallback,
};

fn emit(event: Value) {
    let mut out = io::stdout().lock();
    if writeln!(out, "{event}").and_then(|_| out.flush()).is_err() {
        std::process::exit(1);
    }
}

#[derive(Debug)]
struct UI;
impl UiCallback for UI {
    fn request_pin(&self) -> Option<String> {
        None
    }
    fn request_touch(&self) {}
    fn processing(&self) {}
    fn fingerprint_enrollment_feedback(&self, _: u32, _: Option<EnrollSampleStatus>) {}
    fn cable_qr_code(&self, _: CableRequestType, url: String) {
        emit(json!({"kind":"qr","value":url}));
    }
    fn dismiss_qr_code(&self) {
        emit(json!({"kind":"waiting"}))
    }
    fn cable_status_update(&self, _: CableState) {}
}

fn run() -> Result<Value, &'static str> {
    let mut input = io::stdin().lock();
    let mut line = String::new();
    (&mut input)
        .take(65538)
        .read_line(&mut line)
        .map_err(|_| "DataError")?;
    let req = Ceremony::parse(line.strip_suffix('\n').ok_or("DataError")?)?;
    // No QR, Bluetooth, or network access until the native browser UI explicitly opts in.
    emit(json!({"kind":"ready","rp":req.rp,"create":req.create}));
    let mut consent = [0u8; 9];
    input.read_exact(&mut consent).map_err(|_| "AbortError")?;
    if &consent != b"continue\n" {
        return Err("AbortError");
    }
    drop(input);
    std::thread::spawn(|| {
        let mut byte = [0u8];
        let _ = io::stdin().read_exact(&mut byte);
        std::process::exit(1); // The owning tab closed its pipe.
    });
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|_| "UnknownError")?;
    runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(120), async {
            let mode = if req.create {
                CableRequestType::DiscoverableMakeCredential
            } else {
                CableRequestType::GetAssertion
            };
            let mut phone = connect_cable_authenticator(mode, &UI)
                .await
                .map_err(|_| "NotAllowedError")?;
            let answer = phone
                .exchange_passkey(&req.command)
                .await
                .map_err(|e| match e {
                    WebauthnCError::Ctap(CtapError::Ctap2CredentialExcluded) => "InvalidStateError",
                    _ => "NotAllowedError",
                })?;
            req.response(&answer)
        })
        .await
        .map_err(|_| "NotAllowedError")?
    })
}

fn main() {
    std::panic::set_hook(Box::new(|_| {}));
    match run() {
        Ok(credential) => emit(json!({"kind":"result","credential":credential})),
        Err(name) => emit(json!({"kind":"error","name":name})),
    }
}

#[cfg(test)]
#[path = "ceremony/tests.rs"]
mod tests;
