//! NetworkManager backend over D-Bus (pure-Rust zbus) for provisioning.
//!
//! Unlike the `nmcli` backend, this stores the PSK in NetworkManager's
//! system-owned profile (root-only keyfile), so the appliance reconnects on
//! its own after a reboot or an access-point outage.
//!
//! Join semantics, chosen so a failed attempt never breaks a working setup:
//! 1. add a fresh profile `stephania-<hex ssid>` (secured) or
//!    `stephania-<hex ssid>-open` (autoconnect, DHCP);
//! 2. activate it on the Wi-Fi device and wait for ACTIVATED (≤ 35 s);
//! 3. on success delete older profiles with the same id (and, for a secured
//!    join, the open profile for that SSID); on failure delete only the new
//!    profile, leaving any previous profile untouched. Joining an open
//!    network therefore never deletes the secured profile of the same name.
//!
//! "wpa-psk" in the BLE protocol means a passphrase network: WPA2-Personal
//! or WPA3-Personal. When no access point with the SSID offers PSK, the
//! profile uses key-mgmt `sae` (WPA3-only networks).
//!
//! The PSK crosses only the local system bus to NetworkManager and is never
//! logged; errors are reduced to fixed strings.

use crate::provisioning::{hex, WifiConfiguration, WifiSecurity};
use crate::provisioning_gatt::{NetworkBackend, ScanResult, WifiLink};
use std::collections::HashMap;
use std::time::{Duration, Instant};
use zbus::blocking::{proxy::Builder, Connection, Proxy};
use zbus::proxy::CacheProperties;
use zbus::zvariant::{OwnedObjectPath, OwnedValue, Value};

const NM: &str = "org.freedesktop.NetworkManager";
const NM_PATH: &str = "/org/freedesktop/NetworkManager";
const DEVICE_TYPE_WIFI: u32 = 2;
const ACTIVE_STATE_ACTIVATED: u32 = 2;
const ACTIVE_STATE_DEACTIVATED: u32 = 4;
pub const JOIN_TIMEOUT: Duration = Duration::from_secs(35);
const SCAN_WAIT: Duration = Duration::from_secs(10);
/// Results of a scan this recent are returned at once instead of scanning
/// again (and waiting up to SCAN_WAIT): the list a phone gets right after
/// `warm_up`, or when it asks again, is the one just made.
const SCAN_FRESH_MS: i64 = 30_000;

/// Whether NetworkManager's `LastScan` (ms of CLOCK_BOOTTIME, -1 or 0 when
/// it never scanned) is at most SCAN_FRESH_MS old at `now_ms`.
pub fn scan_is_fresh(last_scan_ms: i64, now_ms: i64) -> bool {
    last_scan_ms > 0 && now_ms >= last_scan_ms && now_ms - last_scan_ms <= SCAN_FRESH_MS
}

/// CLOCK_BOOTTIME in ms, the clock of NetworkManager's `LastScan`.
fn boottime_ms() -> Option<i64> {
    #[cfg(target_os = "linux")]
    {
        let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
        // SAFETY: clock_gettime writes one timespec through a valid pointer.
        if unsafe { libc::clock_gettime(libc::CLOCK_BOOTTIME, &mut ts) } == 0 {
            // 64-bit Linux (every target of this crate): both fields are i64.
            let (secs, nanos): (i64, i64) = (ts.tv_sec, ts.tv_nsec);
            return Some(secs * 1000 + nanos / 1_000_000);
        }
    }
    None
}
// NMDeviceState: below DISCONNECTED the device cannot scan (UNMANAGED, or
// UNAVAILABLE: no wpa_supplicant, radio off or rfkill, firmware missing).
const DEVICE_STATE_DISCONNECTED: u32 = 30;

/// Whether a Wi-Fi device in this NMDeviceState can scan. Below DISCONNECTED
/// its access point list is empty and RequestScan fails, which must not be
/// reported as "no networks".
pub fn wifi_can_scan(state: u32) -> bool {
    state >= DEVICE_STATE_DISCONNECTED
}

/// The Wi-Fi link from the device's NMDeviceState and NetworkManager's
/// `Startup` (true until it has tried the saved profiles once after boot,
/// so a profile that will rejoin is not reported as down meanwhile).
pub fn wifi_link(device_state: u32, nm_starting: bool) -> WifiLink {
    match device_state {
        100 => WifiLink::Up,                // ACTIVATED
        40..=90 => WifiLink::Connecting,    // PREPARE … SECONDARIES
        _ if nm_starting => WifiLink::Connecting,
        _ => WifiLink::Down,
    }
}

// NM80211ApFlags / NM80211ApSecurityFlags
const AP_FLAGS_PRIVACY: u32 = 0x1;
const SEC_KEY_MGMT_PSK: u32 = 0x100;
const SEC_KEY_MGMT_8021X: u32 = 0x200;
const SEC_KEY_MGMT_SAE: u32 = 0x400;

/// Map access-point flags to the protocol's security names.
pub fn security_name(flags: u32, wpa_flags: u32, rsn_flags: u32) -> &'static str {
    let sec = wpa_flags | rsn_flags;
    if sec & SEC_KEY_MGMT_8021X != 0 {
        "enterprise"
    } else if sec & (SEC_KEY_MGMT_PSK | SEC_KEY_MGMT_SAE) != 0 {
        "wpa-psk"
    } else if flags & AP_FLAGS_PRIVACY != 0 {
        "unsupported" // WEP or unknown privacy scheme
    } else if sec == 0 {
        "open"
    } else {
        "unsupported" // e.g. OWE-only
    }
}

/// Key management for a passphrase network, from the access points that
/// carry its SSID: `wpa-psk` when any offers PSK (WPA2 or WPA2/WPA3
/// transition), `sae` when they offer only SAE (WPA3-Personal only).
pub fn passphrase_key_mgmt(aps: &[(u32, u32)]) -> &'static str {
    let any = |bit| aps.iter().any(|(wpa, rsn)| (wpa | rsn) & bit != 0);
    if !any(SEC_KEY_MGMT_PSK) && any(SEC_KEY_MGMT_SAE) { "sae" } else { "wpa-psk" }
}

/// NetworkManager signal strength (0–100 %) to an approximate dBm.
pub fn strength_to_rssi(strength: u8) -> i32 {
    i32::from(strength.min(100)) / 2 - 100
}

pub fn profile_id(ssid: &[u8]) -> String {
    format!("stephania-{}", hex(ssid))
}

/// Open networks get their own profile, so joining one never replaces a
/// secured profile for the same name.
pub fn open_profile_id(ssid: &[u8]) -> String {
    format!("{}-open", profile_id(ssid))
}

fn profile_id_for(config: &WifiConfiguration) -> String {
    match config.security {
        WifiSecurity::Open => open_profile_id(&config.ssid),
        WifiSecurity::WpaPsk(_) => profile_id(&config.ssid),
    }
}

fn uuid_v4() -> String {
    let mut b = [0u8; 16];
    let _ = ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = hex(&b);
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

type Settings<'a> = HashMap<&'static str, HashMap<&'static str, Value<'a>>>;

/// Connection settings for AddConnection. Public for unit tests.
/// `key_mgmt` applies to passphrase networks ([`passphrase_key_mgmt`]).
pub fn connection_settings<'a>(config: &'a WifiConfiguration, interface: &'a str, uuid: &'a str, key_mgmt: &'static str) -> Settings<'a> {
    let mut s: Settings = HashMap::new();
    s.insert("connection", HashMap::from([
        ("id", Value::from(profile_id_for(config))),
        ("uuid", Value::from(uuid)),
        ("type", Value::from("802-11-wireless")),
        ("interface-name", Value::from(interface)),
        ("autoconnect", Value::from(true)),
        // Keep trying when the access point is away (venue Wi-Fi switched on
        // after the device): NetworkManager's default gives up after 4
        // attempts and blocks the profile for 5 minutes.
        ("autoconnect-retries", Value::from(0i32)),
    ]));
    s.insert("802-11-wireless", HashMap::from([
        ("ssid", Value::from(config.ssid.clone())),
        ("mode", Value::from("infrastructure")),
    ]));
    if let WifiSecurity::WpaPsk(psk) = &config.security {
        // psk-flags 0 (default) = system-owned: stored by NM, root-only.
        s.insert("802-11-wireless-security", HashMap::from([
            ("key-mgmt", Value::from(key_mgmt)),
            ("psk", Value::from(psk.as_str())),
        ]));
    }
    s.insert("ipv4", HashMap::from([("method", Value::from("auto"))]));
    s.insert("ipv6", HashMap::from([("method", Value::from("auto"))]));
    s
}

struct AccessPoint {
    ssid: Vec<u8>,
    strength: u8,
    flags: u32,
    wpa: u32,
    rsn: u32,
}

pub struct NetworkManagerDbus {
    conn: Connection,
    pub interface: String,
}

fn proxy<'a>(conn: &Connection, path: &'a str, iface: &'a str) -> Result<Proxy<'a>, String> {
    Builder::<Proxy>::new(conn)
        .destination(NM).map_err(|_| "dbus")?
        .path(path).map_err(|_| "dbus path")?
        .interface(iface).map_err(|_| "dbus")?
        .cache_properties(CacheProperties::No)
        .build()
        .map_err(|_| "NetworkManager unavailable".to_string())
}

impl NetworkManagerDbus {
    pub fn new(interface: &str) -> Result<Self, String> {
        let conn = Connection::system().map_err(|_| "system bus unavailable")?;
        Ok(Self { conn, interface: interface.to_owned() })
    }

    fn device(&self) -> Result<OwnedObjectPath, String> {
        let nm = proxy(&self.conn, NM_PATH, NM)?;
        let devices: Vec<OwnedObjectPath> = nm.call("GetDevices", &()).map_err(|_| "GetDevices failed")?;
        for d in devices {
            let dev = proxy(&self.conn, d.as_str(), "org.freedesktop.NetworkManager.Device")?;
            let ty: u32 = dev.get_property("DeviceType").unwrap_or_default();
            let name: String = dev.get_property("Interface").unwrap_or_default();
            drop(dev);
            if ty == DEVICE_TYPE_WIFI && name == self.interface {
                return Ok(d);
            }
        }
        Err("wifi device not found".into())
    }

    fn profiles_with_id(&self, id: &str) -> Result<Vec<OwnedObjectPath>, String> {
        let settings = proxy(&self.conn, "/org/freedesktop/NetworkManager/Settings", "org.freedesktop.NetworkManager.Settings")?;
        let list: Vec<OwnedObjectPath> = settings.call("ListConnections", &()).map_err(|_| "ListConnections failed")?;
        let mut out = Vec::new();
        for c in list {
            let conn = proxy(&self.conn, c.as_str(), "org.freedesktop.NetworkManager.Settings.Connection")?;
            let s: HashMap<String, HashMap<String, OwnedValue>> = match conn.call("GetSettings", &()) { Ok(s) => s, Err(_) => continue };
            drop(conn);
            let this_id = s.get("connection").and_then(|c| c.get("id")).and_then(|v| String::try_from(v.clone()).ok());
            if this_id.as_deref() == Some(id) { out.push(c); }
        }
        Ok(out)
    }

    fn delete(&self, path: &OwnedObjectPath) {
        if let Ok(p) = proxy(&self.conn, path.as_str(), "org.freedesktop.NetworkManager.Settings.Connection") {
            let _: Result<(), _> = p.call("Delete", &());
        }
    }

    fn access_points(&self, device: &OwnedObjectPath) -> Result<Vec<AccessPoint>, String> {
        let wifi = proxy(&self.conn, device.as_str(), "org.freedesktop.NetworkManager.Device.Wireless")?;
        let aps: Vec<OwnedObjectPath> = wifi.call("GetAllAccessPoints", &()).map_err(|_| "GetAllAccessPoints failed")?;
        let mut out = Vec::new();
        for ap in aps {
            let p = proxy(&self.conn, ap.as_str(), "org.freedesktop.NetworkManager.AccessPoint")?;
            out.push(AccessPoint {
                ssid: p.get_property("Ssid").unwrap_or_default(),
                strength: p.get_property("Strength").unwrap_or(0),
                flags: p.get_property("Flags").unwrap_or(0),
                wpa: p.get_property("WpaFlags").unwrap_or(0),
                rsn: p.get_property("RsnFlags").unwrap_or(0),
            });
        }
        Ok(out)
    }

    fn wait_active(&self, active: &OwnedObjectPath) -> Result<(), String> {
        let deadline = Instant::now() + JOIN_TIMEOUT;
        while Instant::now() < deadline {
            let p = proxy(&self.conn, active.as_str(), "org.freedesktop.NetworkManager.Connection.Active")?;
            match p.get_property::<u32>("State") {
                Ok(ACTIVE_STATE_ACTIVATED) => return Ok(()),
                Ok(ACTIVE_STATE_DEACTIVATED) | Err(_) => return Err("activation failed".into()), // object gone = failed
                Ok(_) => std::thread::sleep(Duration::from_millis(250)),
            }
        }
        Err("activation timed out".into())
    }
}

impl NetworkBackend for NetworkManagerDbus {
    fn scan(&mut self) -> Result<Vec<ScanResult>, String> {
        let device = self.device()?;
        let state: u32 = proxy(&self.conn, device.as_str(), "org.freedesktop.NetworkManager.Device")?
            .get_property("State").map_err(|_| "device state unavailable")?;
        if !wifi_can_scan(state) {
            eprintln!("stephania-provision: wifi scan: {} is not usable (NetworkManager device state {state})", self.interface);
            return Err("wifi device unavailable".into());
        }
        let wifi = proxy(&self.conn, device.as_str(), "org.freedesktop.NetworkManager.Device.Wireless")?;
        let before: i64 = wifi.get_property("LastScan").unwrap_or(-1);
        let fresh = boottime_ms().is_some_and(|now| scan_is_fresh(before, now));
        // May fail with "scan already in progress"/rate limiting: then just
        // use the most recent results.
        let requested = !fresh && wifi.call::<_, _, ()>("RequestScan", &(HashMap::<&str, Value>::new(),)).is_ok();
        if requested {
            let deadline = Instant::now() + SCAN_WAIT;
            while Instant::now() < deadline && wifi.get_property::<i64>("LastScan").unwrap_or(before) == before {
                std::thread::sleep(Duration::from_millis(200));
            }
        }
        drop(wifi);
        let mut out = Vec::new();
        for ap in self.access_points(&device)? {
            let Ok(ssid) = String::from_utf8(ap.ssid) else { continue }; // non-UTF-8 SSIDs cannot be represented in JSON text
            out.push(ScanResult { ssid, rssi: strength_to_rssi(ap.strength), security: security_name(ap.flags, ap.wpa, ap.rsn).into() });
        }
        Ok(out)
    }

    fn warm_up(&mut self) {
        let Ok(device) = self.device() else { return };
        let usable = proxy(&self.conn, device.as_str(), "org.freedesktop.NetworkManager.Device")
            .and_then(|d| d.get_property::<u32>("State").map_err(|_| "device state unavailable".to_string()))
            .is_ok_and(wifi_can_scan);
        let Ok(wifi) = proxy(&self.conn, device.as_str(), "org.freedesktop.NetworkManager.Device.Wireless") else { return };
        let last: i64 = wifi.get_property("LastScan").unwrap_or(-1);
        if usable && !boottime_ms().is_some_and(|now| scan_is_fresh(last, now)) {
            // Returns as soon as NetworkManager accepted it; the scan runs on.
            let _ = wifi.call::<_, _, ()>("RequestScan", &(HashMap::<&str, Value>::new(),));
        }
    }

    fn connect(&mut self, config: &WifiConfiguration) -> Result<(), String> {
        let device = self.device()?;
        let id = profile_id_for(config);
        let mut previous = self.profiles_with_id(&id)?;
        let key_mgmt = match config.security {
            WifiSecurity::Open => "wpa-psk", // unused
            WifiSecurity::WpaPsk(_) => {
                // A secured join supersedes an open profile for the same name.
                previous.extend(self.profiles_with_id(&open_profile_id(&config.ssid))?);
                let aps = self.access_points(&device).unwrap_or_default();
                passphrase_key_mgmt(&aps.iter().filter(|a| a.ssid == config.ssid).map(|a| (a.wpa, a.rsn)).collect::<Vec<_>>())
            }
        };
        let uuid = uuid_v4();
        let settings_proxy = proxy(&self.conn, "/org/freedesktop/NetworkManager/Settings", "org.freedesktop.NetworkManager.Settings")?;
        let added: OwnedObjectPath = settings_proxy
            .call("AddConnection", &(connection_settings(config, &self.interface, &uuid, key_mgmt),))
            .map_err(|_| "AddConnection failed")?;
        let nm = proxy(&self.conn, NM_PATH, NM)?;
        let root = OwnedObjectPath::try_from("/").expect("root path");
        let activated: Result<OwnedObjectPath, _> = nm.call("ActivateConnection", &(&added, &device, &root));
        let result = match activated {
            Ok(active) => self.wait_active(&active),
            Err(_) => Err("activation failed".into()),
        };
        match result {
            Ok(()) => { for p in previous { self.delete(&p); } Ok(()) }
            Err(e) => { self.delete(&added); Err(e) }
        }
    }
    fn wifi(&mut self) -> WifiLink {
        let Ok(device) = self.device() else { return WifiLink::Down };
        let state = proxy(&self.conn, device.as_str(), "org.freedesktop.NetworkManager.Device")
            .and_then(|d| d.get_property::<u32>("State").map_err(|_| "device state unavailable".into()))
            .unwrap_or(0);
        let starting = proxy(&self.conn, NM_PATH, NM).is_ok_and(|nm| nm.get_property::<bool>("Startup").unwrap_or(false));
        wifi_link(state, starting)
    }

    fn wired(&mut self) -> bool {
        const DEVICE_TYPE_ETHERNET: u32 = 1;
        const DEVICE_STATE_ACTIVATED: u32 = 100;
        let Ok(nm) = proxy(&self.conn, NM_PATH, NM) else { return false };
        let Ok(devices): Result<Vec<OwnedObjectPath>, _> = nm.call("GetDevices", &()) else { return false };
        devices.iter().any(|d| proxy(&self.conn, d.as_str(), "org.freedesktop.NetworkManager.Device").is_ok_and(|dev| {
            dev.get_property::<u32>("DeviceType").unwrap_or_default() == DEVICE_TYPE_ETHERNET
                && dev.get_property::<u32>("State").unwrap_or_default() == DEVICE_STATE_ACTIVATED
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wifi_link_follows_networkmanager() {
        assert_eq!(wifi_link(100, false), WifiLink::Up);
        for s in [40, 50, 60, 70, 80, 90] { assert_eq!(wifi_link(s, false), WifiLink::Connecting, "{s}"); }
        for s in [0, 10, 20, 30, 110, 120] { assert_eq!(wifi_link(s, false), WifiLink::Down, "{s}"); }
        // Right after boot, before NetworkManager tried the saved profile.
        assert_eq!(wifi_link(30, true), WifiLink::Connecting);
        assert_eq!(wifi_link(100, true), WifiLink::Up);
    }

    #[test]
    fn recent_scan_results_are_reused() {
        assert!(scan_is_fresh(100_000, 100_000));
        assert!(scan_is_fresh(100_000, 130_000));
        assert!(!scan_is_fresh(100_000, 130_001));
        // Never scanned, or a LastScan from the future (clock confusion).
        assert!(!scan_is_fresh(-1, 5_000));
        assert!(!scan_is_fresh(0, 5_000));
        assert!(!scan_is_fresh(9_000, 5_000));
    }

    #[test]
    fn scan_needs_a_usable_device() {
        // UNKNOWN, UNMANAGED, UNAVAILABLE (e.g. no wpa_supplicant) cannot scan.
        for s in [0, 10, 20] { assert!(!wifi_can_scan(s), "{s}"); }
        // DISCONNECTED through ACTIVATED and beyond can.
        for s in [30, 40, 100, 110] { assert!(wifi_can_scan(s), "{s}"); }
    }

    #[test]
    fn security_mapping() {
        assert_eq!(security_name(0, 0, 0), "open");
        assert_eq!(security_name(1, 0, SEC_KEY_MGMT_PSK), "wpa-psk");
        assert_eq!(security_name(1, SEC_KEY_MGMT_PSK, 0), "wpa-psk");
        assert_eq!(security_name(1, 0, SEC_KEY_MGMT_SAE), "wpa-psk");
        assert_eq!(security_name(1, 0, SEC_KEY_MGMT_8021X), "enterprise");
        assert_eq!(security_name(1, 0, 0), "unsupported");
        assert_eq!(security_name(0, 0, 0x800), "unsupported");
    }

    #[test]
    fn strength_mapping() {
        assert_eq!(strength_to_rssi(100), -50);
        assert_eq!(strength_to_rssi(0), -100);
        assert_eq!(strength_to_rssi(255), -50);
    }

    #[test]
    fn settings_store_psk_system_owned_and_autoconnect() {
        let cfg = WifiConfiguration { ssid: b"LT Hall".to_vec(), security: WifiSecurity::WpaPsk("correct horse".into()) };
        let s = connection_settings(&cfg, "wlan0", "u", "wpa-psk");
        assert_eq!(s["connection"]["id"], Value::from("stephania-4c542048616c6c"));
        assert_eq!(s["802-11-wireless-security"]["key-mgmt"], Value::from("wpa-psk"));
        assert_eq!(s["connection"]["autoconnect"], Value::from(true));
        assert_eq!(s["connection"]["autoconnect-retries"], Value::from(0i32), "never stops rejoining");
        assert_eq!(s["802-11-wireless"]["ssid"], Value::from(b"LT Hall".to_vec()));
        assert_eq!(s["802-11-wireless-security"]["psk"], Value::from("correct horse"));
        assert!(!s["802-11-wireless-security"].contains_key("psk-flags"), "default 0 = stored by NM");
        let open = WifiConfiguration { ssid: b"Open".to_vec(), security: WifiSecurity::Open };
        let o = connection_settings(&open, "wlan0", "u", "wpa-psk");
        assert!(!o.contains_key("802-11-wireless-security"));
        assert_eq!(o["connection"]["id"], Value::from("stephania-4f70656e-open"), "never the secured profile's id");
        let sae = connection_settings(&cfg, "wlan0", "u", "sae");
        assert_eq!(sae["802-11-wireless-security"]["key-mgmt"], Value::from("sae"));
    }

    #[test]
    fn wpa3_only_networks_use_sae() {
        assert_eq!(passphrase_key_mgmt(&[(0, SEC_KEY_MGMT_SAE)]), "sae");
        assert_eq!(passphrase_key_mgmt(&[(0, SEC_KEY_MGMT_SAE | SEC_KEY_MGMT_PSK)]), "wpa-psk", "transition mode");
        assert_eq!(passphrase_key_mgmt(&[(0, SEC_KEY_MGMT_SAE), (SEC_KEY_MGMT_PSK, 0)]), "wpa-psk");
        assert_eq!(passphrase_key_mgmt(&[]), "wpa-psk");
    }

    #[test]
    fn uuid_format() {
        let u = uuid_v4();
        assert_eq!(u.len(), 36);
        assert_eq!(&u[14..15], "4");
        assert_ne!(u, uuid_v4());
    }
}
