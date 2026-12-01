//! Stephania provisioning service.
//!
//! Owns the ownership state and Wi-Fi provisioning logic and exposes GATT
//! characteristic semantics on a local Unix socket
//! (`/run/stephania/provisioning.sock`, docs/IPC.md framing). The BlueZ GATT
//! adapter is a separate thin process that forwards characteristic reads and
//! writes here; it is not implemented yet.
//!
//! Methods (protocol v3, contracts/ble-protocol.md):
//! `gatt.request {peer, fragment_hex}` → `{response_hex|null, message_id, authenticated}`;
//! the GATT adapter indicates `response_hex` fragmented under `message_id`.
//! `authenticated` says whether `peer` has completed a claim or an
//! owner-authenticated operation on this link; the adapter lets other
//! centrals hold the single-central gate only briefly.
//! `gatt.disconnect {peer}` drops that peer's partial transfer. Factory reset
//! is intentionally not reachable over the socket: it needs physical
//! confirmation, a `factory-reset` file the owner puts on the card's SELECTOR
//! partition, and runs at boot as `stephania-provision factory-reset`
//! (stephania-factory-reset.service, crate::factory_reset) before this
//! service starts.
#[cfg(unix)]
fn main() {
    if std::env::args().nth(1).as_deref() == Some("factory-reset") {
        let plan = stephania::factory_reset::ResetPlan::device_defaults(|k| std::env::var(k).ok());
        match plan.run() {
            Ok(stephania::factory_reset::Outcome::NotRequested) => eprintln!("stephania-provision: no factory reset requested"),
            Ok(stephania::factory_reset::Outcome::Reset { removed }) => {
                eprintln!("stephania-provision: factory reset done ({removed} entries removed); the device is unclaimed");
            }
            Err(e) => {
                eprintln!("stephania-provision: factory reset failed: {e}");
                std::process::exit(2);
            }
        }
        return;
    }
    if let Err(e) = unix::run() {
        eprintln!("stephania-provision: {e}");
        std::process::exit(2);
    }
}

#[cfg(not(unix))]
fn main() {
    eprintln!("stephania-provision requires a Unix platform");
    std::process::exit(2);
}

#[cfg(unix)]
mod unix {
    use serde_json::{json, Value};
    use std::path::PathBuf;
    use std::time::Instant;
    use stephania::ipc::{self, PeerPolicy};
    use stephania::nm::{NetworkManagerBackend, Nmcli};
    use stephania::provisioning::{hex, OwnershipManager};
    use stephania::management_tokens::TokenStore;
    use stephania::provisioning_gatt::{FileOwnershipStore, Management, NetworkBackend, OtpSource, OwnershipStore, RpcService, ScanResult};

    fn env_path(key: &str, default: &str) -> PathBuf {
        std::env::var_os(key).filter(|v| !v.is_empty()).map(PathBuf::from).unwrap_or_else(|| default.into())
    }

    /// Deterministic network for the virtual lab only. The Wi-Fi is up once
    /// joined, or from the start like a device rebooting with a saved
    /// profile: `STEPHANIA_VIRTUAL_WIFI=up`, or `rejoining:<ms>` (connecting
    /// for that long after start, then up).
    #[cfg(feature = "ci-virtual")]
    struct VirtualNetwork { joined: bool, up_at: Option<Instant> }
    #[cfg(feature = "ci-virtual")]
    impl VirtualNetwork {
        fn from_env() -> Self {
            let spec = std::env::var("STEPHANIA_VIRTUAL_WIFI").unwrap_or_default();
            let up_at = match spec.split_once(':') {
                Some(("rejoining", ms)) => ms.parse().ok().map(|ms| Instant::now() + std::time::Duration::from_millis(ms)),
                _ if spec == "up" => Some(Instant::now()),
                _ => None,
            };
            Self { joined: false, up_at }
        }
    }
    #[cfg(feature = "ci-virtual")]
    impl NetworkBackend for VirtualNetwork {
        fn scan(&mut self) -> Result<Vec<ScanResult>, String> {
            Ok(vec![ScanResult { ssid: "virtual-lab".into(), rssi: -40, security: "wpa-psk".into() }])
        }
        fn connect(&mut self, config: &stephania::provisioning::WifiConfiguration) -> Result<(), String> {
            if config.ssid == b"virtual-lab" { self.joined = true; Ok(()) } else { Err("not found".into()) }
        }
        fn wifi(&mut self) -> stephania::provisioning_gatt::WifiLink {
            use stephania::provisioning_gatt::WifiLink;
            match self.up_at {
                _ if self.joined => WifiLink::Up,
                Some(at) if Instant::now() >= at => WifiLink::Up,
                Some(_) => WifiLink::Connecting,
                None => WifiLink::Down,
            }
        }
        fn wired(&mut self) -> bool {
            std::env::var("STEPHANIA_VIRTUAL_WIRED").is_ok_and(|v| v == "1")
        }
    }

    /// How long an enroll right after a Wi-Fi join waits for stephania-pki
    /// (started by the NetworkManager dispatcher) to certify the new address,
    /// so the phone also gets an address URL where mDNS does not pass. The
    /// phone's enroll timeout is 15 s.
    const ENROLL_ADDRESS_WAIT: std::time::Duration = std::time::Duration::from_secs(8);

    pub fn run() -> Result<(), String> {
        let socket = env_path("STEPHANIA_PROVISION_SOCKET", "/run/stephania/provisioning.sock");
        let credentials = env_path("STEPHANIA_CREDENTIALS_DIR", "/data/stephania/credentials");
        let policy = PeerPolicy::from_env()?;
        let store = FileOwnershipStore { path: credentials.join("ownership.json") };
        let state = store.load();
        // The first phone to claim an unclaimed device owns it (protocol v3);
        // a factory reset at boot (or re-flashing the card) resets ownership.
        let ownership = OwnershipManager::new(state);
        eprintln!("stephania-provision: ownership {}", ownership.reported_state());
        // LAN enrollment (management.enroll): endpoint from stephania-pki, token
        // hashes shared with the control plane. Missing PKI fails closed.
        let management = Management {
            pki_dir: env_path("STEPHANIA_PKI_DIR", "/data/stephania/pki"),
            tokens: TokenStore { path: env_path("STEPHANIA_MANAGEMENT_TOKENS", "/data/stephania/tokens/tokens.json") },
            // Maintenance code secret for Connect (docs/MAINTENANCE.md), unset
            // where the image has no stephania-maint.
            otp: std::env::var_os("STEPHANIA_MAINT_SOCKET").filter(|v| !v.is_empty()).map(|v| OtpSource::Socket(v.into())),
        };
        // The claim's blink code (contracts/ble-protocol.md, "Device identity").
        let led_spec = std::env::var("STEPHANIA_LED").unwrap_or_else(|_| "auto".into());
        let indicator = || -> Box<dyn stephania::led::Indicator> {
            match stephania::led::SysfsLed::from_spec(&led_spec, std::path::Path::new("/sys/class/leds")) {
                Some(led) => {
                    eprintln!("stephania-provision: claim blink codes on {}", led.dir().display());
                    Box::new(led)
                }
                None => Box::new(stephania::led::NoLed),
            }
        };
        let backend = std::env::var("STEPHANIA_NETWORK_BACKEND").unwrap_or_else(|_| "nm".into());
        match backend.as_str() {
            // Default: NetworkManager over D-Bus (stores the PSK for reboot
            // reconnection). `nmcli` remains as a fallback backend.
            #[cfg(feature = "networkmanager")]
            "nm" => {
                let iface = std::env::var("STEPHANIA_WIFI_INTERFACE").unwrap_or_else(|_| "wlan0".into());
                let backend = stephania::nm_dbus::NetworkManagerDbus::new(&iface)?;
                serve(&socket, &policy, RpcService::new(ownership, backend, store).with_management(management).with_indicator(indicator())
                    .with_address_wait(Box::new(stephania::pki::interface_addresses), ENROLL_ADDRESS_WAIT))
            }
            "nmcli" => {
                let secrets_dir = env_path("STEPHANIA_PROVISION_RUNTIME", "/run/stephania/provision");
                std::fs::create_dir_all(&secrets_dir).map_err(|e| format!("runtime dir: {e}"))?;
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&secrets_dir, std::fs::Permissions::from_mode(0o700)).map_err(|e| format!("runtime dir: {e}"))?;
                let iface = std::env::var("STEPHANIA_WIFI_INTERFACE").unwrap_or_else(|_| "wlan0".into());
                serve(&socket, &policy, RpcService::new(ownership, NetworkManagerBackend { runner: Nmcli, interface: iface, secrets_dir }, store).with_management(management).with_indicator(indicator())
                    .with_address_wait(Box::new(stephania::pki::interface_addresses), ENROLL_ADDRESS_WAIT))
            }
            #[cfg(feature = "ci-virtual")]
            "virtual" => serve(&socket, &policy, RpcService::new(ownership, VirtualNetwork::from_env(), store).with_management(management).with_indicator(indicator())),
            other => Err(format!("unsupported STEPHANIA_NETWORK_BACKEND: {other}")),
        }
    }

    fn unhex(s: &str) -> Option<Vec<u8>> {
        if !s.len().is_multiple_of(2) || !s.is_ascii() { return None; }
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).ok()).collect()
    }

    fn valid_peer(p: &str) -> bool {
        (1..=64).contains(&p.len()) && p.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b':' | b'-' | b'_' | b'.'))
    }

    fn handle<N: NetworkBackend, S: OwnershipStore>(service: &mut RpcService<N, S>, frame: &[u8]) -> Value {
        let err = |id: Option<&str>, code: &str, msg: &str| json!({"version":1,"request_id":id,"ok":false,"error":{"code":code,"message":msg}});
        let Ok(Value::Object(req)) = serde_json::from_slice::<Value>(frame) else { return err(None, "invalid_request", "not a JSON object") };
        let id = req.get("request_id").and_then(Value::as_str).filter(|s| (1..=64).contains(&s.len()));
        let Some(id) = id else { return err(None, "invalid_request", "invalid request_id") };
        if req.get("version") != Some(&json!(1)) { return err(Some(id), "unsupported_version", "version must be 1"); }
        let params = req.get("params").and_then(Value::as_object);
        let Some(peer) = params.and_then(|p| p.get("peer")).and_then(Value::as_str).filter(|p| valid_peer(p)) else {
            return err(Some(id), "invalid_params", "peer required");
        };
        let result = match req.get("method").and_then(Value::as_str) {
            Some("gatt.request") => {
                let Some(fragment) = params.and_then(|p| p.get("fragment_hex")).and_then(Value::as_str).and_then(unhex).filter(|f| !f.is_empty()) else {
                    return err(Some(id), "invalid_params", "fragment_hex required");
                };
                let message_id = fragment[0];
                let response = service.handle_fragment(peer, &fragment, Instant::now());
                json!({"response_hex": response.map(|b| hex(&b)), "message_id": message_id, "authenticated": service.authenticated(peer)})
            }
            Some("gatt.disconnect") => { service.disconnect(peer); json!({}) }
            _ => return err(Some(id), "unknown_method", "unknown method"),
        };
        json!({"version":1,"request_id":id,"ok":true,"result":result})
    }

    /// One connection at a time: provisioning is low-rate and the service is
    /// single-owner state, so serial handling is the simplest bounded design.
    fn serve<N: NetworkBackend, S: OwnershipStore>(socket: &std::path::Path, policy: &PeerPolicy, mut service: RpcService<N, S>) -> Result<(), String> {
        let listener = ipc::bind(socket).map_err(|e| format!("bind {}: {e}", socket.display()))?;
        eprintln!("stephania-provision: listening on {}", socket.display());
        let own = unsafe_getuid();
        for conn in listener.incoming() {
            let Ok(mut stream) = conn else { continue };
            let _ = stream.set_read_timeout(Some(ipc::IO_TIMEOUT));
            let _ = stream.set_write_timeout(Some(ipc::IO_TIMEOUT));
            let permitted = match ipc::peer_uid(&stream) { Some(uid) => policy.allows(uid, own), None => !cfg!(target_os = "linux") };
            if !permitted {
                let _ = ipc::write_frame(&mut stream, br#"{"version":1,"request_id":null,"ok":false,"error":{"code":"forbidden","message":"peer not permitted"}}"#);
                continue;
            }
            while let Ok(Some(frame)) = ipc::read_frame(&mut stream) {
                let body = serde_json::to_vec(&handle(&mut service, &frame)).unwrap_or_default();
                if ipc::write_frame(&mut stream, &body).is_err() { break; }
            }
        }
        Ok(())
    }

    fn unsafe_getuid() -> u32 {
        // SAFETY: getuid has no preconditions and cannot fail.
        unsafe { libc::getuid() }
    }
}
