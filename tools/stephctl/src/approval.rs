//! Phone approvals (docs/AUTH.md "Approvals"). stephctl keeps no
//! credential: for each run it makes a token in memory, asks the device
//! for one scope, and waits until the owner allows it in Stephania Connect.
//! The token ends with the run (`Grant` drop) or after an hour.
//!
//! First contact: the device's CA was fetched unverified, so nothing but
//! the token's hash goes out until the pin Connect copies (Universal
//! Clipboard, or pasted) matches it.
use crate::api;
use serde_json::json;
use std::time::{Duration, Instant};

pub const PIN_PREFIX: &str = "stephania-pin:";
/// A request waits this long on the device (Approvals::PENDING_S).
const WAIT: Duration = Duration::from_secs(120);
const POLL: Duration = Duration::from_secs(1);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Scope {
    Status,
    Update,
    Maintenance,
    MaintenanceRoot,
}

impl Scope {
    pub fn as_str(self) -> &'static str {
        match self {
            Scope::Status => "status",
            Scope::Update => "update",
            Scope::Maintenance => "maintenance",
            Scope::MaintenanceRoot => "maintenance_root",
        }
    }
}

/// Why no approval came.
#[derive(Debug, PartialEq, Eq)]
pub enum Refused {
    Denied,
    Conflict,
    TimedOut,
    /// First contact: the pin Connect copied names another certificate.
    OtherDevice,
    /// First contact: what was pasted is not the line Connect copies.
    NotAPin,
    Device(String),
}

/// `t3g_` + 64 hex: the device keeps only its SHA-256.
pub fn new_token() -> Result<String, String> {
    let mut b = [0u8; 32];
    ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut b).map_err(|_| "random source failed".to_string())?;
    Ok(format!("t3g_{}", b.iter().map(|x| format!("{x:02x}")).collect::<String>()))
}

/// The name Connect shows: this computer's host name, printable, at most 64.
pub fn client_name() -> String {
    let raw = std::process::Command::new("hostname").arg("-s").output().ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .unwrap_or_default();
    printable_name(&raw)
}

fn printable_name(raw: &str) -> String {
    let name: String = raw.chars().filter(|c| !c.is_control()).take(64).collect();
    if name.trim().is_empty() { "a computer".into() } else { name }
}

/// `stephania-pin:<64 hex>` → the hex, anything else → None.
pub fn parse_pin(text: &str) -> Option<String> {
    let hex = text.trim().strip_prefix(PIN_PREFIX)?;
    (hex.len() == 64 && hex.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))).then(|| hex.to_string())
}

/// What a state answer means for the waiting loop.
fn settled(state: &str) -> Option<Result<(), Refused>> {
    match state {
        "approved" => Some(Ok(())),
        "denied" => Some(Err(Refused::Denied)),
        "conflict" => Some(Err(Refused::Conflict)),
        "pending" => None,
        other => Some(Err(Refused::Device(format!("unexpected state {other}")))),
    }
}

/// An approved token and the pinned connection it works on; ends itself on
/// the device when dropped.
pub struct Grant {
    client: api::Client,
    token: String,
}

impl Grant {
    pub fn call(&self, method: &str, path: &str, body: Option<&serde_json::Value>) -> Result<api::Response, ureq::Error> {
        self.client.call(method, path, body, Some(&self.token))
    }
}

impl Drop for Grant {
    fn drop(&mut self) {
        let _ = self.client.call("DELETE", "/api/v1/approvals/current", None, Some(&self.token));
    }
}

/// Sends the request: Ok(()) when it waits, Err on refusal.
fn ask(client: &api::Client, token: &str, scope: Scope, first_contact: bool) -> Result<(), Refused> {
    let body = json!({"client": client_name(), "scope": scope.as_str(), "first_contact": first_contact,
        "token_sha256": api::sha256_hex(token.as_bytes())});
    let r = client.call("POST", "/api/v1/approvals", Some(&body), None).map_err(|e| Refused::Device(e.to_string()))?;
    match (r.status, r.error_code()) {
        (201, _) => Ok(()),
        (409, "approval_conflict") => Err(Refused::Conflict),
        (st, code) => Err(Refused::Device(format!("{st}: {code}"))),
    }
}

/// Polls the request's state with the token until it settles or lapses.
fn wait(client: &api::Client, token: &str, until: Instant) -> Result<(), Refused> {
    while Instant::now() < until {
        let r = client.call("GET", "/api/v1/approvals/current", None, Some(token)).map_err(|e| Refused::Device(e.to_string()))?;
        match r.status {
            200 => if let Some(done) = settled(r.body["state"].as_str().unwrap_or("")) { return done },
            // The request lapsed (expired rows are not found).
            401 => return Err(Refused::TimedOut),
            st => return Err(Refused::Device(format!("{st}: {}", r.error_code()))),
        }
        std::thread::sleep(POLL);
    }
    Err(Refused::TimedOut)
}

/// One approval for a device whose CA is pinned.
pub fn request(client: api::Client, scope: Scope, device: &str) -> Result<Grant, Refused> {
    let token = new_token().map_err(Refused::Device)?;
    let until = Instant::now() + WAIT;
    ask(&client, &token, scope, false)?;
    eprintln!("Allow it in Stephania Connect: open the app on your phone ({} wants to reach {device}).", client_name());
    wait(&client, &token, until)?;
    Ok(Grant { client, token })
}

/// First contact: asks over a connection to the CA fetched unverified, and
/// sends the token only after `pin(until)` (Connect's copy of the device CA
/// pin) matches `seen_sha256`.
pub fn first_contact(client: api::Client, scope: Scope, device: &str, seen_sha256: &str,
    pin: impl FnOnce(Instant) -> Result<String, Refused>) -> Result<Grant, Refused> {
    let token = new_token().map_err(Refused::Device)?;
    let until = Instant::now() + WAIT;
    ask(&client, &token, scope, true)?;
    eprintln!("Allow it in Stephania Connect: open the app on your phone ({} wants to reach {device} for the first time).", client_name());
    if pin(until)? != seen_sha256 {
        return Err(Refused::OtherDevice);
    }
    wait(&client, &token, until)?;
    Ok(Grant { client, token })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tokens_are_fresh_and_well_formed() {
        let (a, b) = (new_token().unwrap(), new_token().unwrap());
        assert_ne!(a, b);
        assert!(a.starts_with("t3g_") && a.len() == 68 && a[4..].bytes().all(|c| c.is_ascii_hexdigit()));
    }

    #[test]
    fn pins_are_exact() {
        let hex = "ab".repeat(32);
        assert_eq!(parse_pin(&format!("stephania-pin:{hex}\n")), Some(hex.clone()));
        for bad in [format!("stephania-pin:{}", "AB".repeat(32)), format!("stephania-pin:{}", &hex[..62]), hex.clone(),
            format!("stephania-pair:1?ca={hex}"), format!("stephania-pin:{hex} extra")] {
            assert_eq!(parse_pin(&bad), None, "{bad}");
        }
    }

    #[test]
    fn states() {
        assert_eq!(settled("pending"), None);
        assert_eq!(settled("approved"), Some(Ok(())));
        assert_eq!(settled("denied"), Some(Err(Refused::Denied)));
        assert_eq!(settled("conflict"), Some(Err(Refused::Conflict)));
        assert!(matches!(settled("weird"), Some(Err(Refused::Device(_)))));
    }

    #[test]
    fn names_are_printable() {
        assert_eq!(printable_name("MacBook-Pro"), "MacBook-Pro");
        assert_eq!(printable_name("a\u{1b}[2Jb"), "a[2Jb");
        assert_eq!(printable_name("  "), "a computer");
        assert_eq!(printable_name(&"x".repeat(80)).len(), 64);
    }
}
