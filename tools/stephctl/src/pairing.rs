//! The pairing string Stephania Connect copies for `stephctl pair`
//! (docs/MAINTENANCE.md): a LAN token issued for this computer, the device's
//! name and addresses, and the SHA-256 of its CA. Examples, valid and
//! invalid: contracts/fixtures/pairing/v1.json (also used by Connect).
//!
//! Everything in it ends up in URLs, the config file and the ssh command
//! line, so each field is checked against its exact shape.
use std::net::IpAddr;

pub const PREFIX: &str = "stephania-pair:1?";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pairing {
    /// `<host>.local`
    pub host: String,
    /// Private, link-local or ULA addresses, as the device reported them.
    pub ips: Vec<String>,
    pub port: u16,
    /// Lower-case hex SHA-256 of the device CA (DER).
    pub ca_sha256: String,
    /// `t3b_` + 64 hex.
    pub token: String,
    pub token_id: String,
}

fn hex_of(s: &str, len: usize) -> bool { s.len() == len && s.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)) }

/// A `.local` host name of DNS labels (letters, digits, inner hyphens).
fn local_host(h: &str) -> bool {
    let Some(name) = h.strip_suffix(".local") else { return false };
    !name.is_empty() && h.len() <= 253 && name.split('.').all(|l| {
        !l.is_empty() && l.len() <= 63 && !l.starts_with('-') && !l.ends_with('-')
            && l.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
    })
}

/// Addresses a device on the LAN can have (what its CA may certify).
fn lan_address(ip: &IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_private() || v4.is_link_local(),
        IpAddr::V6(v6) => (v6.segments()[0] & 0xfe00) == 0xfc00 || (v6.segments()[0] & 0xffc0) == 0xfe80,
    }
}

pub fn parse(text: &str) -> Result<Pairing, String> {
    let bad = |why: &str| Err(format!("not a Stephania pairing ({why}); copy it again in Stephania Connect"));
    let Some(query) = text.trim().strip_prefix(PREFIX) else { return bad("unknown format") };
    let (mut host, mut port, mut ca, mut token, mut id) = (None, None, None, None, None);
    let mut ips = Vec::new();
    for part in query.split('&') {
        let Some((k, v)) = part.split_once('=') else { return bad("malformed field") };
        let slot = match k {
            "host" => &mut host,
            "port" => &mut port,
            "ca" => &mut ca,
            "token" => &mut token,
            "id" => &mut id,
            "ip" => {
                let Ok(ip) = v.parse::<IpAddr>() else { return bad("bad address") };
                if !lan_address(&ip) { return bad("address not on a LAN") }
                ips.push(ip.to_string());
                continue;
            }
            _ => return bad("unknown field"),
        };
        if slot.replace(v.to_string()).is_some() { return bad("repeated field") }
    }
    let (Some(host), Some(port), Some(ca), Some(token), Some(id)) = (host, port, ca, token, id) else { return bad("missing field") };
    if !local_host(&host) { return bad("bad host name") }
    let Ok(port) = port.parse::<u16>() else { return bad("bad port") };
    if port == 0 { return bad("bad port") }
    if !hex_of(&ca, 64) { return bad("bad certificate hash") }
    if !token.strip_prefix("t3b_").is_some_and(|t| hex_of(t, 64)) { return bad("bad token") }
    if !hex_of(&id, 8) { return bad("bad token id") }
    Ok(Pairing { host, ips, port, ca_sha256: ca, token, token_id: id })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn fixture() -> Value {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../contracts/fixtures/pairing/v1.json");
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
    }

    #[test]
    fn parses_what_connect_builds() {
        let doc = fixture();
        let valid = doc["valid"].as_array().unwrap();
        assert!(valid.len() >= 2);
        for v in valid {
            let p = parse(v["string"].as_str().unwrap()).unwrap();
            let ips: Vec<String> = v["ips"].as_array().unwrap().iter().map(|i| i.as_str().unwrap().to_string()).collect();
            assert_eq!(p, Pairing {
                host: v["host"].as_str().unwrap().into(),
                ips,
                port: v["port"].as_u64().unwrap() as u16,
                ca_sha256: v["ca_sha256"].as_str().unwrap().into(),
                token: v["token"].as_str().unwrap().into(),
                token_id: v["token_id"].as_str().unwrap().into(),
            });
        }
    }

    #[test]
    fn refuses_every_malformed_pairing() {
        let doc = fixture();
        let invalid = doc["invalid"].as_array().unwrap();
        assert!(invalid.len() >= 10);
        for v in invalid {
            assert!(parse(v["string"].as_str().unwrap()).is_err(), "accepted: {}", v["why"]);
        }
        assert!(parse("").is_err());
    }
}
