//! Factory reset with physical confirmation.
//!
//! The Raspberry Pi 5 has no button Stephania can use, so the physical
//! confirmation is the microSD card itself: the owner takes the card out,
//! puts an empty file named `factory-reset` (or `factory-reset.txt`, which
//! is what a text editor on Windows or macOS tends to save) on the small
//! FAT partition labelled SELECTOR that every computer can open, and puts
//! the card back. `stephania-factory-reset.service` runs
//! `stephania-provision factory-reset` as root early at boot, before any
//! Stephania service, Wi-Fi or the first-boot setup start.
//!
//! A reset removes everything that grants access to the device or belongs
//! to the previous owner (docs/AUTH.md, docs/MAINTENANCE.md):
//! ownership (BLE claim), enrolled LAN tokens, the control database
//! (Studio accounts and sessions, camera credentials, LAN token
//! revocations, scenes), the revocation journal, the bootstrap token, the
//! maintenance state (SSH user and host CAs, host key, maintenance code
//! secret, KRL, window state), the device PKI (both CAs and certificates),
//! uploaded assets, the pre-update data snapshot (so a later rollback cannot
//! bring the old database back) and the Wi-Fi profiles Stephania created.
//! Directories are emptied, not removed, so their owners and modes (from
//! systemd-tmpfiles and StateDirectory=) stay as they are. Every secret is
//! created again by its service on the next start (stephania-pki,
//! stephania-maint, stephania-control, stephania-firstboot).
//!
//! The trigger file is removed last: a power loss during the reset makes
//! the next boot reset again, and a reset never half-happens silently.
use std::io;
use std::path::{Path, PathBuf};

/// Names accepted on the SELECTOR partition.
pub const TRIGGER_NAMES: [&str; 2] = ["factory-reset", "factory-reset.txt"];

#[derive(Debug, Clone)]
pub struct ResetPlan {
    /// Directory holding the trigger file (the SELECTOR partition).
    pub trigger_dir: PathBuf,
    /// Directories whose contents are removed.
    pub empty_dirs: Vec<PathBuf>,
    /// Single files that are removed.
    pub files: Vec<PathBuf>,
    /// NetworkManager keyfile directory: `stephania-*` profiles are removed.
    pub nm_connections: Option<PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// No trigger file: nothing was changed.
    NotRequested,
    /// Reset done; the number of entries removed.
    Reset { removed: usize },
}

impl ResetPlan {
    /// The reference image's paths (os/image/customize.sh, systemd/).
    pub fn device_defaults(env: impl Fn(&str) -> Option<String>) -> Self {
        let path = |key: &str, default: &str| PathBuf::from(env(key).filter(|v| !v.is_empty()).unwrap_or_else(|| default.to_owned()));
        let var_lib = path("STEPHANIA_STATE_DIR", "/var/lib/stephania");
        let empty_dirs = ["credentials", "tokens", "control", "maint", "maint-home", "pki", "assets", "inbox"]
            .iter().map(|d| var_lib.join(d)).chain([path("STEPHANIA_SNAPSHOT_DIR", "/data/stephania/update/snapshot")]).collect();
        Self {
            trigger_dir: path("STEPHANIA_FACTORY_RESET_DIR", "/boot/selector"),
            empty_dirs,
            files: vec![path("STEPHANIA_CONTROL_ENV", "/data/stephania/config/control.env")],
            nm_connections: Some(path("STEPHANIA_NM_CONNECTIONS", "/etc/NetworkManager/system-connections")),
        }
    }

    pub fn triggers(&self) -> Vec<PathBuf> {
        TRIGGER_NAMES.iter().map(|n| self.trigger_dir.join(n)).filter(|p| p.symlink_metadata().is_ok()).collect()
    }

    /// Runs the reset if a trigger file is present.
    pub fn run(&self) -> io::Result<Outcome> {
        let triggers = self.triggers();
        if triggers.is_empty() {
            return Ok(Outcome::NotRequested);
        }
        let mut removed = 0;
        for dir in &self.empty_dirs {
            removed += empty_dir(dir, |_| true)?;
        }
        for file in &self.files {
            removed += remove_entry(file)?;
        }
        if let Some(nm) = &self.nm_connections {
            removed += empty_dir(nm, |name| name.starts_with("stephania-"))?;
        }
        sync_dir(&self.trigger_dir);
        for t in triggers {
            std::fs::remove_file(&t).map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", t.display())))?;
        }
        sync_dir(&self.trigger_dir);
        Ok(Outcome::Reset { removed })
    }
}

/// Removes the entries of `dir` whose names pass `select`; a missing
/// directory counts as empty. Symbolic links are removed, never followed.
fn empty_dir(dir: &Path, select: impl Fn(&str) -> bool) -> io::Result<usize> {
    let entries = match std::fs::read_dir(dir) {
        Ok(e) => e,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(0),
        Err(e) => return Err(io::Error::new(e.kind(), format!("{}: {e}", dir.display()))),
    };
    let mut removed = 0;
    for entry in entries {
        let entry = entry?;
        if select(&entry.file_name().to_string_lossy()) {
            removed += remove_entry(&entry.path())?;
        }
    }
    sync_dir(dir);
    Ok(removed)
}

fn remove_entry(path: &Path) -> io::Result<usize> {
    let result = match path.symlink_metadata() {
        Ok(m) if m.is_dir() => std::fs::remove_dir_all(path),
        Ok(_) => std::fs::remove_file(path),
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(0),
        Err(e) => Err(e),
    };
    result.map(|()| 1).map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", path.display())))
}

fn sync_dir(dir: &Path) {
    if let Ok(d) = std::fs::File::open(dir) {
        let _ = d.sync_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plan(root: &Path) -> ResetPlan {
        let root = root.to_path_buf();
        ResetPlan::device_defaults(move |key| {
            Some(match key {
                "STEPHANIA_STATE_DIR" => root.join("var/lib/stephania"),
                "STEPHANIA_SNAPSHOT_DIR" => root.join("data/update/snapshot"),
                "STEPHANIA_FACTORY_RESET_DIR" => root.join("boot/selector"),
                "STEPHANIA_CONTROL_ENV" => root.join("data/config/control.env"),
                "STEPHANIA_NM_CONNECTIONS" => root.join("etc/nm"),
                _ => return None,
            }.display().to_string())
        })
    }

    fn put(path: &Path, content: &str) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, content).unwrap();
    }

    #[test]
    fn runs_only_with_a_trigger_and_clears_every_credential() {
        let root = std::env::temp_dir().join(format!("stephania-reset-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let p = plan(&root);
        let v = root.join("var/lib/stephania");
        let state = [
            "credentials/ownership.json", "tokens/tokens.json", "control/control.db", "control/control.db-wal",
            "control/revocations.jsonl", "maint/state.json", "maint/ssh_host_ed25519_key", "maint/user_ca.pub",
            "pki/ca-key.pem", "pki/ca.pem", "pki/pc-ca-key.pem", "pki/pc-ca.pem", "pki/endpoint.json", "assets/0123456789abcdef.png", "inbox/upload/x",
            "maint-home/.bash_history",
        ];
        for f in state { put(&v.join(f), "old owner"); }
        put(&root.join("data/update/snapshot/control.db"), "old db");
        put(&root.join("data/config/control.env"), "STEPHANIA_CONTROL_TOKEN=old");
        put(&root.join("data/config/hostname"), "stephania-abcd");
        put(&root.join("etc/nm/stephania-6c6162.nmconnection"), "psk=old");
        put(&root.join("etc/nm/venue.nmconnection"), "not ours");
        put(&root.join("boot/selector/autoboot.txt"), "[all]\nboot_partition=2\n");

        // No trigger: nothing changes.
        assert_eq!(p.run().unwrap(), Outcome::NotRequested);
        assert!(v.join("control/control.db").exists());

        put(&root.join("boot/selector/factory-reset.txt"), "");
        let Outcome::Reset { removed } = p.run().unwrap() else { panic!("reset expected") };
        assert!(removed >= state.len() + 3);
        for f in state { assert!(!v.join(f).exists(), "{f} survived the reset"); }
        for d in ["credentials", "tokens", "control", "maint", "pki"] {
            assert!(v.join(d).is_dir(), "{d} must stay (owner and mode come from systemd)");
        }
        assert!(!root.join("data/update/snapshot/control.db").exists(), "a rollback must not restore the old database");
        assert!(!root.join("data/config/control.env").exists());
        assert!(!root.join("etc/nm/stephania-6c6162.nmconnection").exists());
        assert!(root.join("etc/nm/venue.nmconnection").exists(), "only Stephania's Wi-Fi profiles");
        assert!(root.join("data/config/hostname").exists());
        assert!(root.join("boot/selector/autoboot.txt").exists());
        assert!(p.triggers().is_empty(), "the trigger is consumed");
        assert_eq!(p.run().unwrap(), Outcome::NotRequested);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn never_follows_symbolic_links() {
        let root = std::env::temp_dir().join(format!("stephania-reset-link-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let p = plan(&root);
        put(&root.join("outside/keep"), "x");
        std::fs::create_dir_all(root.join("var/lib/stephania/control")).unwrap();
        std::os::unix::fs::symlink(root.join("outside"), root.join("var/lib/stephania/control/link")).unwrap();
        put(&root.join("boot/selector/factory-reset"), "");
        p.run().unwrap();
        assert!(root.join("outside/keep").exists());
        assert!(root.join("var/lib/stephania/control/link").symlink_metadata().is_err());
        std::fs::remove_dir_all(&root).unwrap();
    }
}
