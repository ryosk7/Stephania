//! `stephctl update stephctl`: replace this program with the latest release.
//!
//! Trust is the release key, not the download: SHA256SUMS must carry an
//! Ed25519 signature by the key in os/release/keys/release-signing.pub
//! (built into stephctl), the archive must have the hash it lists, and the
//! new program must report the release's version before it replaces this
//! one. Only newer versions are installed. The replacement is a rename in
//! the program's own directory, so an interrupted update leaves the old
//! program in place.
use ring::digest::{digest, SHA256};
use ring::signature::{UnparsedPublicKey, ED25519};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::time::Duration;

const LATEST: &str = "https://api.github.com/repos/ryosk7/Stephania/releases/latest";
const DOWNLOAD: &str = "https://github.com/ryosk7/Stephania/releases/download";
const RELEASE_KEY: &str = include_str!("../../../os/release/keys/release-signing.pub");

/// The release this program came from; development builds say so.
pub const VERSION: &str = match option_env!("STEPHANIA_RELEASE_VERSION") {
    Some(v) => v,
    None => concat!(env!("CARGO_PKG_VERSION"), "-dev"),
};

/// The release archive built for this computer (release.yml, job stephctl).
pub fn archive_name(version: &str) -> Option<String> {
    let (target, ext) = if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        ("aarch64-apple-darwin", "tar.gz")
    } else if cfg!(all(target_os = "macos", target_arch = "x86_64")) {
        ("x86_64-apple-darwin", "tar.gz")
    } else if cfg!(all(target_os = "linux", target_arch = "aarch64")) {
        ("aarch64-unknown-linux-gnu", "tar.gz")
    } else if cfg!(all(target_os = "linux", target_arch = "x86_64")) {
        ("x86_64-unknown-linux-gnu", "tar.gz")
    } else if cfg!(all(target_os = "windows", target_arch = "x86_64")) {
        ("x86_64-pc-windows-msvc", "zip")
    } else {
        return None;
    };
    Some(format!("stephctl-{version}-{target}.{ext}"))
}

/// `1.2.3` → (1, 2, 3); a pre-release or development suffix sorts before
/// the release it precedes.
fn parse(v: &str) -> Option<(u64, u64, u64, bool)> {
    let (core, pre) = match v.split_once('-') { Some((c, _)) => (c, true), None => (v, false) };
    let mut it = core.split('.').map(|p| p.parse::<u64>().ok());
    let r = (it.next()??, it.next()??, it.next()??, !pre);
    it.next().is_none().then_some(r)
}

/// Whether `candidate` is a newer release than `current`.
pub fn newer(candidate: &str, current: &str) -> bool {
    match (parse(candidate), parse(current)) {
        (Some(c), Some(o)) => c > o,
        (Some(_), None) => true,
        _ => false,
    }
}

/// The raw 32-byte key of an Ed25519 public key PEM (SPKI: the key is the
/// last 32 bytes of the 44-byte DER).
fn raw_key(pem: &str) -> Option<Vec<u8>> {
    let b64: String = pem.lines().filter(|l| !l.starts_with("-----")).collect();
    let der = base64_decode(&b64)?;
    (der.len() == 44).then(|| der[12..].to_vec())
}

fn base64_decode(s: &str) -> Option<Vec<u8>> {
    let val = |c: u8| match c {
        b'A'..=b'Z' => Some(c - b'A'),
        b'a'..=b'z' => Some(c - b'a' + 26),
        b'0'..=b'9' => Some(c - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    };
    let bytes: Vec<u8> = s.bytes().filter(|&c| c != b'=' && !c.is_ascii_whitespace()).collect();
    let mut out = Vec::with_capacity(bytes.len() * 3 / 4);
    for chunk in bytes.chunks(4) {
        let v: Vec<u8> = chunk.iter().map(|&c| val(c)).collect::<Option<_>>()?;
        let n = v.iter().enumerate().fold(0u32, |acc, (i, &x)| acc | (u32::from(x) << (18 - 6 * i)));
        out.extend_from_slice(&n.to_be_bytes()[1..v.len()]);
    }
    Some(out)
}

/// Checks SHA256SUMS against its signature and returns the hash it lists
/// for `name`.
pub fn signed_hash(sums: &[u8], sig: &[u8], name: &str, key_pem: &str) -> Result<String, String> {
    let key = raw_key(key_pem).ok_or("the built-in release key is not an Ed25519 key")?;
    UnparsedPublicKey::new(&ED25519, key).verify(sums, sig).map_err(|_| "SHA256SUMS is not signed by the release key")?;
    let text = std::str::from_utf8(sums).map_err(|_| "SHA256SUMS is not text")?;
    text.lines()
        .find_map(|l| l.split_once("  ").filter(|(_, f)| *f == name).map(|(h, _)| h.to_string()))
        .filter(|h| h.len() == 64 && h.bytes().all(|c| c.is_ascii_hexdigit()))
        .ok_or_else(|| format!("{name} is not in the signed SHA256SUMS"))
}

fn hex(bytes: &[u8]) -> String { bytes.iter().map(|b| format!("{b:02x}")).collect() }

fn agent() -> ureq::Agent {
    ureq::Agent::config_builder()
        .timeout_connect(Some(Duration::from_secs(10)))
        .timeout_global(Some(Duration::from_secs(120)))
        .build()
        .into()
}

fn get(agent: &ureq::Agent, url: &str) -> Result<Vec<u8>, String> {
    let mut r = agent.get(url).call().map_err(|e| format!("{url}: {e}"))?;
    r.body_mut().with_config().limit(64 << 20).read_to_vec().map_err(|e| format!("{url}: {e}"))
}

/// The newest published release, e.g. `0.2.9`.
pub fn latest() -> Result<String, String> {
    let body = get(&agent(), LATEST)?;
    let v: Value = serde_json::from_slice(&body).map_err(|_| "the release list is not JSON")?;
    let tag = v["tag_name"].as_str().ok_or("no release found")?;
    let version = tag.strip_prefix('v').unwrap_or(tag).to_string();
    parse(&version).map(|_| version.clone()).ok_or_else(|| format!("unexpected release tag {tag}"))
}

/// Downloads, verifies and installs `version` over the running program.
/// Returns where it was installed.
pub fn install(version: &str) -> Result<PathBuf, String> {
    let name = archive_name(version).ok_or("no stephctl release is built for this computer")?;
    let agent = agent();
    let base = format!("{DOWNLOAD}/v{version}");
    let sums = get(&agent, &format!("{base}/SHA256SUMS"))?;
    let sig = get(&agent, &format!("{base}/SHA256SUMS.sig"))?;
    let want = signed_hash(&sums, &sig, &name, RELEASE_KEY)?;
    let archive = get(&agent, &format!("{base}/{name}"))?;
    if hex(digest(&SHA256, &archive).as_ref()) != want.to_ascii_lowercase() {
        return Err(format!("{name} does not match the signed SHA256SUMS"));
    }
    let exe = std::env::current_exe().and_then(|p| p.canonicalize()).map_err(|e| format!("cannot locate stephctl: {e}"))?;
    let dir = exe.parent().ok_or("stephctl has no directory")?;
    let work = dir.join(format!(".stephctl-update-{}", std::process::id()));
    let result = unpack_and_swap(&archive, &name, version, &exe, &work);
    let _ = std::fs::remove_dir_all(&work);
    result.map(|()| exe)
}

fn unpack_and_swap(archive: &[u8], name: &str, version: &str, exe: &Path, work: &Path) -> Result<(), String> {
    std::fs::create_dir(work).map_err(|e| format!("cannot write next to {} ({e}); install the new release archive by hand", exe.display()))?;
    let file = work.join(name);
    std::fs::write(&file, archive).map_err(|e| e.to_string())?;
    // tar reads .tar.gz everywhere and .zip on Windows 10 and later.
    let ok = std::process::Command::new("tar").arg("-xf").arg(&file).arg("-C").arg(work)
        .status().map_err(|e| format!("tar: {e}"))?.success();
    if !ok { return Err("cannot unpack the release archive".into()) }
    let folder = name.trim_end_matches(".tar.gz").trim_end_matches(".zip");
    let new = work.join(folder).join(if cfg!(windows) { "stephctl.exe" } else { "stephctl" });
    // The new program must run here and be the release it claims to be.
    let out = std::process::Command::new(&new).arg("--version").output().map_err(|e| format!("the new stephctl does not run: {e}"))?;
    let said = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if said != format!("stephctl {version}") {
        return Err(format!("the new stephctl reports '{said}', not {version}"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(exe).map(|m| m.permissions().mode() & 0o777).unwrap_or(0o755);
        std::fs::set_permissions(&new, std::fs::Permissions::from_mode(mode)).map_err(|e| e.to_string())?;
    }
    // Windows cannot replace a running program, but can rename it.
    if cfg!(windows) {
        let old = exe.with_extension("old.exe");
        let _ = std::fs::remove_file(&old);
        std::fs::rename(exe, &old).map_err(|e| e.to_string())?;
    }
    std::fs::rename(&new, exe).map_err(|e| format!("cannot replace {}: {e}", exe.display()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::rand::SystemRandom;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    #[test]
    fn only_newer_releases() {
        assert!(newer("0.2.9", "0.2.8"));
        assert!(newer("0.2.10", "0.2.9"));
        assert!(newer("1.0.0", "0.9.99"));
        assert!(newer("0.2.9", "0.2.9-dev"));
        assert!(newer("0.2.9", "0.1.0-dev"));
        assert!(!newer("0.2.9", "0.2.9"));
        assert!(!newer("0.2.8", "0.2.9"));
        assert!(!newer("0.2.9-rc.1", "0.2.9"));
        assert!(!newer("v0.2.9", "0.2.8"), "tags are stripped before comparing");
        assert!(!newer("0.2", "0.1.0"));
    }

    #[test]
    fn archive_for_this_computer() {
        if let Some(n) = archive_name("0.2.9") {
            assert!(n.starts_with("stephctl-0.2.9-"));
            assert!(n.ends_with(".tar.gz") || n.ends_with(".zip"));
        }
    }

    #[test]
    fn the_built_in_key_is_the_committed_release_key() {
        assert_eq!(raw_key(RELEASE_KEY).map(|k| k.len()), Some(32));
    }

    fn signed(sums: &str) -> (Vec<u8>, String) {
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
        let pair = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        // SPKI prefix for Ed25519 public keys, then the 32-byte key.
        let mut der = vec![0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00];
        der.extend_from_slice(pair.public_key().as_ref());
        let b64 = base64_encode(&der);
        (pair.sign(sums.as_bytes()).as_ref().to_vec(), format!("-----BEGIN PUBLIC KEY-----\n{b64}\n-----END PUBLIC KEY-----\n"))
    }

    fn base64_encode(b: &[u8]) -> String {
        const A: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        b.chunks(3).flat_map(|c| {
            let n = (u32::from(c[0]) << 16) | (u32::from(*c.get(1).unwrap_or(&0)) << 8) | u32::from(*c.get(2).unwrap_or(&0));
            (0..4).map(move |i| if i <= c.len() { A[((n >> (18 - 6 * i)) & 63) as usize] as char } else { '=' })
        }).collect()
    }

    #[test]
    fn signed_sums_give_the_hash_and_tampering_is_refused() {
        let h = "ab".repeat(32);
        let sums = format!("{h}  stephctl-0.2.9-aarch64-apple-darwin.tar.gz\n{}  stephania-os-pi5.zip\n", "cd".repeat(32));
        let (sig, pem) = signed(&sums);
        assert_eq!(signed_hash(sums.as_bytes(), &sig, "stephctl-0.2.9-aarch64-apple-darwin.tar.gz", &pem), Ok(h));
        assert!(signed_hash(sums.as_bytes(), &sig, "stephctl-0.2.9-x86_64-apple-darwin.tar.gz", &pem).is_err());
        let tampered = sums.replace("ab", "ef");
        assert!(signed_hash(tampered.as_bytes(), &sig, "stephctl-0.2.9-aarch64-apple-darwin.tar.gz", &pem).is_err());
        // Signed by another key: refused even though the file is intact.
        let (_, other) = signed("x");
        assert!(signed_hash(sums.as_bytes(), &sig, "stephctl-0.2.9-aarch64-apple-darwin.tar.gz", &other).is_err());
    }
}
