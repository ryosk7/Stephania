//! Why an update trial failed (docs/UPDATE.md "When a trial fails"), kept
//! on the data partition so the owner learns it from Connect or the API
//! instead of a screen on the device.
//!
//! Whoever rejects the trial writes the report: the trial itself when its
//! health check fails or the deadline passes, the committed slot when the
//! trial never reached confirmation (crash, panic, hang, power loss). The
//! log is the tail of what the trial boot wrote to `trial.log` (streamed
//! there by stephania-trial-log.service) and, after a kernel panic, of the
//! kernel log the panic left in RAM (pstore/ramoops).
//!
//! The control plane reads `last-trial.json` (world-readable, written
//! atomically by root, never through a link) and reports the update as
//! failed with this reason when the report is newer than the install.
use super::{create_private, remove_if_exists, sync_dir};
use serde_json::{json, Value};
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// Lines of each log kept in the report.
pub const LOG_LINES: usize = 40;
/// Longest line kept; longer lines are cut.
const LINE_MAX: usize = 300;
/// The report file in the report directory.
pub const REPORT: &str = "last-trial.json";
/// What stephania-trial-log.service streams during a trial boot.
pub const TRIAL_LOG: &str = "trial.log";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Report {
    /// The slot of the rejected trial.
    pub slot: String,
    /// Its version, when the writer knows it (the trial itself does).
    pub version: Option<String>,
    pub reason: String,
    /// Unix seconds.
    pub at: u64,
    pub log: Vec<String>,
}

impl Report {
    pub fn to_json(&self) -> Value {
        json!({"slot": self.slot, "version": self.version, "reason": self.reason, "at": self.at, "log": self.log})
    }
}

/// The last `n` non-empty lines of `text`, with control characters removed
/// (a log line cannot move a terminal's cursor or fake a line) and each cut
/// to LINE_MAX characters.
pub fn tail(text: &str, n: usize) -> Vec<String> {
    let lines: Vec<String> = text
        .lines()
        .map(|l| l.chars().filter(|c| !c.is_control()).take(LINE_MAX).collect::<String>())
        .filter(|l| !l.trim().is_empty())
        .collect();
    lines[lines.len().saturating_sub(n)..].to_vec()
}

/// Kernel log a panic left in pstore: the newest `dmesg*` record found in
/// `dirs` (the pstore mount, and where systemd-pstore moves records to).
pub fn pstore_lines(dirs: &[PathBuf], n: usize) -> Vec<String> {
    let mut newest: Option<(std::time::SystemTime, PathBuf)> = None;
    for dir in dirs {
        for path in files_named(dir, "dmesg") {
            let Ok(m) = std::fs::symlink_metadata(&path) else { continue };
            if !m.is_file() { continue; }
            let t = m.modified().unwrap_or(std::time::UNIX_EPOCH);
            if newest.as_ref().is_none_or(|(nt, _)| t > *nt) { newest = Some((t, path)); }
        }
    }
    newest
        .and_then(|(_, p)| std::fs::read(&p).ok())
        .map(|b| tail(&String::from_utf8_lossy(&b), n))
        .unwrap_or_default()
}

/// Files under `dir` (and one level of subdirectories, as systemd-pstore
/// keeps one per boot) whose name starts with `prefix`.
fn files_named(dir: &Path, prefix: &str) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let Ok(entries) = std::fs::read_dir(dir) else { return out };
    for e in entries.flatten() {
        let p = e.path();
        let name = e.file_name().to_string_lossy().into_owned();
        match e.file_type() {
            Ok(t) if t.is_dir() => {
                if let Ok(inner) = std::fs::read_dir(&p) {
                    out.extend(inner.flatten().map(|f| f.path()).filter(|f| f.file_name().is_some_and(|n| n.to_string_lossy().starts_with(prefix))));
                }
            }
            Ok(t) if t.is_file() && name.starts_with(prefix) => out.push(p),
            _ => {}
        }
    }
    out
}

/// The tail of the trial's own log in `dir`.
pub fn trial_log_lines(dir: &Path, n: usize) -> Vec<String> {
    std::fs::read(dir.join(TRIAL_LOG)).map(|b| tail(&String::from_utf8_lossy(&b), n)).unwrap_or_default()
}

/// Log of a report: the panic's kernel log first, then the trial's log,
/// each under a heading line.
pub fn combined_log(pstore: Vec<String>, trial: Vec<String>) -> Vec<String> {
    let mut log = Vec::new();
    if !pstore.is_empty() {
        log.push("--- kernel log before the reset (pstore)".to_string());
        log.extend(pstore);
    }
    if !trial.is_empty() {
        log.push("--- log of the trial boot".to_string());
        log.extend(trial);
    }
    log
}

/// The report directory, created 0755; refuses anything that is not a
/// plain directory (a link planted there is not followed).
pub fn report_dir(dir: &Path) -> Result<(), String> {
    std::fs::DirBuilder::new().recursive(true).mode(0o755).create(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let m = std::fs::symlink_metadata(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    if !m.is_dir() {
        return Err(format!("{}: not a directory", dir.display()));
    }
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o755)).map_err(|e| format!("{}: {e}", dir.display()))
}

/// Writes `last-trial.json` atomically (0644).
pub fn write(dir: &Path, report: &Report) -> Result<(), String> {
    report_dir(dir)?;
    let tmp = dir.join(format!("{REPORT}.new"));
    remove_if_exists(&tmp)?;
    let mut f = create_private(&tmp)?;
    let body = serde_json::to_vec(&report.to_json()).map_err(|e| e.to_string())?;
    f.write_all(&body)
        .and_then(|_| f.set_permissions(std::fs::Permissions::from_mode(0o644)))
        .and_then(|_| f.sync_all())
        .map_err(|e| format!("{}: {e}", tmp.display()))?;
    std::fs::rename(&tmp, dir.join(REPORT)).map_err(|e| e.to_string())?;
    sync_dir(dir);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmpdir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("stephania-report-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn tail_keeps_the_last_lines_without_control_characters() {
        let text = "one\n\ntwo\x1b[2J\nthree\n";
        assert_eq!(tail(text, 2), vec!["two[2J".to_string(), "three".to_string()]);
        assert_eq!(tail(&"x".repeat(1000), 1)[0].len(), LINE_MAX);
        assert!(tail("", 5).is_empty());
    }

    #[test]
    fn the_newest_pstore_dmesg_record_is_read() {
        let d = tmpdir("pstore");
        std::fs::create_dir_all(d.join("boot1")).unwrap();
        std::fs::write(d.join("console-ramoops-0"), "not a panic\n").unwrap();
        std::fs::write(d.join("boot1/dmesg-ramoops-0"), "old\n").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        std::fs::write(d.join("dmesg-ramoops-1"), "Kernel panic - not syncing: VFS: Unable to mount root fs\n").unwrap();
        assert_eq!(pstore_lines(&[d.clone(), d.join("missing")], 5), vec!["Kernel panic - not syncing: VFS: Unable to mount root fs".to_string()]);
        assert!(pstore_lines(&[d.join("missing")], 5).is_empty());
    }

    #[test]
    fn the_combined_log_names_its_parts() {
        assert!(combined_log(vec![], vec![]).is_empty());
        let log = combined_log(vec!["panic".into()], vec!["started".into()]);
        assert_eq!(log, vec!["--- kernel log before the reset (pstore)", "panic", "--- log of the trial boot", "started"]);
    }

    #[test]
    fn the_report_is_written_atomically_and_readable_by_all() {
        let d = tmpdir("write").join("report");
        let r = Report { slot: "B".into(), version: Some("0.2.12".into()), reason: "it did not start".into(), at: 42, log: vec!["a".into()] };
        write(&d, &r).unwrap();
        let path = d.join(REPORT);
        let v: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(v, r.to_json());
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o644);
        assert!(!d.join(format!("{REPORT}.new")).exists());
    }

    #[test]
    fn a_link_in_place_of_the_directory_is_refused() {
        let d = tmpdir("link");
        std::fs::create_dir_all(d.join("elsewhere")).unwrap();
        std::os::unix::fs::symlink(d.join("elsewhere"), d.join("report")).unwrap();
        let r = Report { slot: "B".into(), version: None, reason: "x".into(), at: 1, log: vec![] };
        assert!(write(&d.join("report"), &r).is_err());
        assert!(!d.join("elsewhere").join(REPORT).exists());
    }
}
