//! Why a device on the LAN does not answer: VPN clients such as Cloudflare
//! WARP route private addresses into their tunnel, so packets for a device
//! on the same Wi-Fi never reach it. stephctl cannot undo that routing; it
//! names the cause so the user does not chase a broken device.

/// The tunnel interface the OS routes `address` through, if any.
pub fn tunnel_for(address: &str) -> Option<String> {
    let ip: std::net::IpAddr = address.trim_start_matches('[').trim_end_matches(']').parse().ok()?;
    let out = if cfg!(target_os = "macos") {
        std::process::Command::new("/sbin/route").args(["-n", "get", &ip.to_string()]).output().ok()?
    } else if cfg!(target_os = "linux") {
        std::process::Command::new("ip").args(["route", "get", &ip.to_string()]).output().ok()?
    } else {
        return None;
    };
    tunnel_in(&String::from_utf8_lossy(&out.stdout))
}

/// Parses `route -n get` (macOS: `interface: utun4`) or `ip route get`
/// (Linux: `... dev CloudflareWARP ...`) output.
pub fn tunnel_in(text: &str) -> Option<String> {
    let iface = text.lines().find_map(|l| l.trim().strip_prefix("interface:").map(|v| v.trim().to_string()))
        .or_else(|| text.split_whitespace().skip_while(|w| *w != "dev").nth(1).map(str::to_string))?;
    let lower = iface.to_ascii_lowercase();
    ["utun", "tun", "wg", "warp", "cloudflare", "ipsec", "ppp", "tailscale", "zt"].iter().any(|p| lower.starts_with(p)).then_some(iface)
}

/// A sentence for "cannot reach", or empty when no address is tunnelled.
pub fn hint(addresses: &[String]) -> String {
    addresses.iter().find_map(|a| tunnel_for(a).map(|i| (a.clone(), i))).map_or_else(String::new, |(a, i)| format!(
        "\n{a} is routed into a VPN tunnel ({i}), not to your Wi-Fi. A VPN such as Cloudflare WARP does this.\n\
         Exclude your local network from it (WARP: Preferences > Advanced > Split Tunnels, or enable local network access) and try again."))
}

#[cfg(test)]
mod tests {
    use super::tunnel_in;

    #[test]
    fn finds_tunnels_in_route_output() {
        let mac = "   route to: 192.168.0.229\ndestination: 192.168.0.229\n  interface: utun4\n      flags: <UP,HOST,DONE>\n";
        assert_eq!(tunnel_in(mac).as_deref(), Some("utun4"));
        assert_eq!(tunnel_in("  interface: en0\n"), None);
        assert_eq!(tunnel_in("192.168.0.229 dev CloudflareWARP table 65743 src 172.16.0.2 uid 1000").as_deref(), Some("CloudflareWARP"));
        assert_eq!(tunnel_in("192.168.0.229 dev wlan0 src 192.168.0.97 uid 1000"), None);
        assert_eq!(tunnel_in(""), None);
    }
}
