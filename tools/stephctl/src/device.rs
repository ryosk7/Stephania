//! `stephctl update device` and the device lines of `stephctl version`: the device's own software (the OS image
//! with every Stephania service), updated from the network by the device
//! itself (docs/UPDATE.md "Updating from the network"). Not stephctl
//! itself, which is installed from the release archives.
use serde_json::Value;

/// States of GET /api/v1/system/update that are still moving.
pub fn active(state: &str) -> bool {
    matches!(state, "checking" | "downloading" | "installing" | "rebooting")
}

fn mb(bytes: u64) -> String { format!("{} MB", (bytes + 500_000) / 1_000_000) }

/// One line for a state answer, e.g.
/// `0.2.8 installed; downloading 0.2.9: 120 MB of 273 MB`.
pub fn line(u: &Value) -> String {
    let s = |k: &str| u[k].as_str().map(crate::telemetry::printable).unwrap_or_default();
    let current = Some(s("current")).filter(|c| !c.is_empty()).unwrap_or_else(|| "unknown version".into());
    let latest = s("latest");
    let to = if latest.is_empty() { "the new version".to_string() } else { latest.clone() };
    let tail = match s("state").as_str() {
        "idle" => "no check yet (stephctl update device --check)".to_string(),
        "checking" => "looking for a newer release".into(),
        "up_to_date" => "up to date".into(),
        "available" => format!("{to} is available (stephctl update device)"),
        "downloading" => match (u["downloaded"].as_u64(), u["size"].as_u64()) {
            (Some(d), Some(t)) if t > 0 => format!("downloading {to}: {} of {} ({}%)", mb(d), mb(t), d * 100 / t),
            _ => format!("downloading {to}"),
        },
        "installing" => format!("installing {to} (keep the device powered)"),
        "rebooting" => format!("restarting with {to}"),
        "failed" => format!("update failed: {}", Some(s("message")).filter(|m| !m.is_empty()).unwrap_or_else(|| "no reason given".into())),
        other => format!("state {other}"),
    };
    format!("{current} installed; {tail}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn st(state: &str, more: Value) -> Value {
        let mut v = json!({"state": state, "current": "0.2.8", "latest": "0.2.9", "size": null, "downloaded": null, "message": null, "at": 1});
        if let (Value::Object(o), Value::Object(m)) = (&mut v, more) { o.extend(m); }
        v
    }

    #[test]
    fn describes_every_state() {
        assert_eq!(line(&st("up_to_date", json!({"latest": "0.2.8"}))), "0.2.8 installed; up to date");
        assert_eq!(line(&st("available", json!({}))), "0.2.8 installed; 0.2.9 is available (stephctl update device)");
        assert_eq!(line(&st("downloading", json!({"size": 273_000_000u64, "downloaded": 91_000_000u64}))),
            "0.2.8 installed; downloading 0.2.9: 91 MB of 273 MB (33%)");
        assert_eq!(line(&st("downloading", json!({}))), "0.2.8 installed; downloading 0.2.9");
        assert_eq!(line(&st("rebooting", json!({}))), "0.2.8 installed; restarting with 0.2.9");
        assert_eq!(line(&st("failed", json!({"message": "streaming is active"}))), "0.2.8 installed; update failed: streaming is active");
        assert_eq!(line(&json!({"state": "idle", "current": null, "latest": null})), "unknown version installed; no check yet (stephctl update device --check)");
    }

    #[test]
    fn device_text_cannot_steer_the_terminal() {
        assert!(!line(&st("failed", json!({"message": "x\u{1b}[2Jy"}))).contains('\u{1b}'));
    }

    #[test]
    fn moving_states() {
        for s in ["checking", "downloading", "installing", "rebooting"] { assert!(active(s), "{s}"); }
        for s in ["idle", "up_to_date", "available", "failed"] { assert!(!active(s), "{s}"); }
    }
}
