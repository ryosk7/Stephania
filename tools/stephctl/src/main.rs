//! stephctl: maintenance access, metrics and updates for a Stephania
//! device from a laptop (docs/MAINTENANCE.md). It keeps no credential:
//! every run asks the device for one operation and waits until the owner
//! allows it in Stephania Connect (docs/AUTH.md "Approvals"); the token
//! lives in memory and ends with the run. HTTPS is pinned to the device CA,
//! which a first contact checks against the pin Connect hands over.
mod api;
mod approval;
mod device;
mod discover;
mod release;
mod route;
mod sshkey;
mod store;
mod telemetry;

use approval::{Grant, Refused, Scope};
use serde_json::Value;
use std::io::{BufRead, IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::{Duration, Instant};
use store::Device;

const DEFAULT_PORT: u16 = 9443;
/// Where `stephctl cp <file> device:` puts uploads (the maintenance inbox).
const INBOX: &str = "/var/lib/stephania/inbox/";

/// A failure with the exit code from docs/MAINTENANCE.md.
struct Fail(u8, String);

impl Fail {
    fn general(msg: impl Into<String>) -> Self { Fail(1, msg.into()) }
    fn unreachable(device: &str) -> Self { Fail(2, format!("cannot reach {device} on the LAN")) }
    /// Unreachable, naming a VPN tunnel that captures one of the addresses.
    fn unreachable_at(device: &str, addresses: &[String]) -> Self { Fail(2, format!("cannot reach {device} on the LAN{}", route::hint(addresses))) }
    fn pin() -> Self { Fail(3, "device certificate changed: refusing (run 'stephctl forget' after a factory reset)".into()) }
}

/// Why the owner's approval did not come (exit 5; 3 for an impostor).
fn refused(r: Refused) -> Fail {
    match r {
        Refused::Denied => Fail(5, "denied in Stephania Connect".into()),
        Refused::Conflict => Fail(5, "two requests reached the device at the same time, so it refused both (did another computer run stephctl?); run it again".into()),
        Refused::TimedOut => Fail(5, "no answer from Stephania Connect within 2 minutes: open the app on your phone and allow the request".into()),
        Refused::OtherDevice => Fail(3, "the device that answered is not the one your phone knows: refusing (nothing was sent to it)".into()),
        Refused::NotAPin => Fail(3, "that is not the line Stephania Connect copies (stephania-pin:…): refusing".into()),
        Refused::Device(e) => Fail::general(format!("the device did not take the request ({e})")),
    }
}

type Result<T> = std::result::Result<T, Fail>;

const USAGE: &str = "usage:
  stephctl ssh [<device>] [--root] [-- <command…>]
  stephctl cp [--root] <src…> <dst>   (device:path, scp syntax)
  stephctl metrics [<device>] [--watch] [--json]
  stephctl metrics [<device>] <name>[,<name>…] [--range 15m|1h|6h|24h|7d|30d] [--watch] [--json]
  stephctl activity [<device>] [--kind <prefix>] [--limit <n>] [--json]
  stephctl update [--check]      stephctl, then every device, to the latest release
  stephctl update stephctl [--check]
  stephctl update device [<device>] [--check] [--no-wait]
  stephctl version               this stephctl and the latest release
  stephctl devices
  stephctl forget <device>

Each command that reaches a device asks for it in Stephania Connect: open
the app on your phone and allow it. stephctl keeps no password, token or key.
<device> is a name from 'stephctl devices', a <host>.local name or an
address; with one known device it can be left out, with none stephctl looks
on the LAN.";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args) {
        Ok(code) => code,
        Err(Fail(code, msg)) => {
            eprintln!("stephctl: {msg}");
            ExitCode::from(code)
        }
    }
}

/// Options shared by the commands. Everything after `--` is the remote command.
#[derive(Default)]
struct Opts {
    positional: Vec<String>,
    remote: Vec<String>,
    root: bool,
    watch: bool,
    json: bool,
    range: Option<telemetry::Range>,
    kind: Option<String>,
    limit: Option<u16>,
    check: bool,
    no_wait: bool,
}

fn parse(args: &[String]) -> Result<Opts> {
    let mut o = Opts::default();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let mut value = |name: &str| it.next().cloned().ok_or_else(|| Fail::general(format!("{name} needs a value")));
        match a.as_str() {
            "--" => { o.remote = it.by_ref().cloned().collect(); break; }
            "--root" => o.root = true,
            "--watch" => o.watch = true,
            "--check" => o.check = true,
            "--no-wait" => o.no_wait = true,
            "--json" => o.json = true,
            "--range" => o.range = Some(telemetry::Range::parse(&value("--range")?).map_err(Fail::general)?),
            "--kind" => o.kind = Some(telemetry::kind(&value("--kind")?).map_err(Fail::general)?),
            "--limit" => o.limit = Some(telemetry::limit(&value("--limit")?).map_err(Fail::general)?),
            s if s.starts_with("--") => return Err(Fail::general(format!("unknown option {s}\n{USAGE}"))),
            _ => o.positional.push(a.clone()),
        }
    }
    Ok(o)
}

fn run(args: &[String]) -> Result<ExitCode> {
    let Some(cmd) = args.first() else {
        println!("{USAGE}");
        return Ok(ExitCode::SUCCESS);
    };
    let o = parse(&args[1..])?;
    let one = |o: &Opts| -> Result<Option<String>> {
        match o.positional.len() {
            0 => Ok(None),
            1 => Ok(Some(o.positional[0].clone())),
            _ => Err(Fail::general(format!("too many arguments\n{USAGE}"))),
        }
    };
    match cmd.as_str() {
        "devices" => devices().map(|_| ExitCode::SUCCESS),
        "ssh" => ssh(one(&o)?.as_deref(), &o),
        "cp" => cp(&o),
        "metrics" => metrics(&o).map(|_| ExitCode::SUCCESS),
        "activity" => activity(one(&o)?.as_deref(), &o).map(|_| ExitCode::SUCCESS),
        "update" => update(&o).map(|_| ExitCode::SUCCESS),
        "forget" => forget(one(&o)?.as_deref().ok_or_else(|| Fail::general("forget needs a device"))?).map(|_| ExitCode::SUCCESS),
        // Only the version: scripts and the self-update check read this line.
        "-V" | "--version" => {
            println!("stephctl {}", release::VERSION);
            Ok(ExitCode::SUCCESS)
        }
        "version" => version().map(|_| ExitCode::SUCCESS),
        "-h" | "--help" | "help" => {
            println!("{USAGE}");
            Ok(ExitCode::SUCCESS)
        }
        other => Err(Fail::general(format!("unknown command {other}\n{USAGE}"))),
    }
}

fn read_line(prompt: &str) -> Result<String> {
    eprint!("{prompt}");
    let _ = std::io::stderr().flush();
    let mut line = String::new();
    std::io::stdin().lock().read_line(&mut line).map_err(|e| Fail::general(e.to_string()))?;
    Ok(line.trim().to_string())
}

// --- Devices and connections ------------------------------------------------

/// Where a command goes: a pinned device, or one to contact for the first time.
enum Target {
    Known(Device),
    New { label: String, host: String, addresses: Vec<String>, port: u16 },
}

fn matches(d: &Device, t: &str) -> bool {
    d.name.eq_ignore_ascii_case(t) || d.host.eq_ignore_ascii_case(t)
        || d.host.eq_ignore_ascii_case(&format!("{t}.local")) || d.addresses.iter().any(|a| a == t)
}

/// A known device by name, host name or address; the only one when none
/// is given; otherwise a device to contact for the first time (by name or
/// address, or the one mDNS finds).
fn target(given: Option<&str>) -> Result<Target> {
    let all = store::load_devices().map_err(Fail::general)?;
    match given {
        None => match all.len() {
            0 => discovered(),
            1 => Ok(Target::Known(all[0].clone())),
            _ => Err(Fail::general(format!(
                "several devices are known, name one: {}",
                all.iter().map(|d| d.name.as_str()).collect::<Vec<_>>().join(", ")
            ))),
        },
        Some(t) => {
            let t = t.trim_end_matches('.');
            if let Some(d) = all.into_iter().find(|d| matches(d, t)) {
                return Ok(Target::Known(d));
            }
            let (t, port) = split_port(t);
            if t.parse::<std::net::IpAddr>().is_ok() {
                return Ok(Target::New { label: t.clone(), host: String::new(), addresses: vec![t], port });
            }
            let host = if t.ends_with(".local") { t.clone() } else { format!("{t}.local") };
            let mut addresses = discover::resolve(&host);
            addresses.push(host.clone());
            Ok(Target::New { label: host.clone(), host, addresses, port })
        }
    }
}

fn discovered() -> Result<Target> {
    eprintln!("Looking for Stephania devices on the LAN…");
    let found = discover::browse(Duration::from_secs(4));
    let pick = match found.len() {
        0 => return Err(Fail(2, "no Stephania device found on the LAN (give its name or address)".into())),
        1 => found[0].clone(),
        _ => {
            for (i, f) in found.iter().enumerate() {
                eprintln!("  {}. {} ({})", i + 1, f.host, f.addresses.join(", "));
            }
            let n: usize = read_line("Device number: ")?.parse().map_err(|_| Fail::general("not a number"))?;
            found.get(n.wrapping_sub(1)).cloned().ok_or_else(|| Fail::general("no such device"))?
        }
    };
    Ok(Target::New { label: pick.host.clone(), host: pick.host, addresses: pick.addresses, port: pick.port })
}

/// A server certificate that does not chain to the pinned CA. rustls'
/// alert can surface as a TLS error or wrapped in an I/O error.
fn is_tls_error(e: &ureq::Error) -> bool {
    matches!(e, ureq::Error::Rustls(_) | ureq::Error::Tls(_)) || {
        let text = format!("{e:?}");
        text.contains("InvalidCertificate") || text.contains("UnknownIssuer") || text.contains("BadSignature")
    }
}

/// A client for the first address that answers with the pinned CA. When
/// none answers, the device may have a new address: ask mDNS and remember
/// it. A certificate that does not chain to the pin is refused (exit 3).
fn connect(device: &mut Device) -> Result<(api::Client, String)> {
    let mut tried = Vec::new();
    let mut candidates = device.addresses.clone();
    if !device.host.is_empty() {
        candidates.push(device.host.clone());
    }
    for round in 0..2 {
        for address in candidates.iter().filter(|a| !tried.contains(*a)).cloned().collect::<Vec<_>>() {
            tried.push(address.clone());
            let client = api::Client::new(&device.ca_pem, &address, device.port).map_err(Fail::general)?;
            match client.call("GET", "/device-ca.pem", None, None) {
                Ok(r) if r.status == 200 => {
                    if round == 1 || !device.addresses.contains(&address) {
                        let mut addresses = vec![address.clone()];
                        addresses.extend(device.addresses.iter().filter(|a| **a != address).cloned());
                        addresses.truncate(4);
                        device.addresses = addresses;
                        let _ = store::upsert_device(device.clone());
                    }
                    return Ok((client, address));
                }
                Ok(_) => {}
                Err(e) if is_tls_error(&e) => return Err(Fail::pin()),
                Err(_) => {}
            }
        }
        if round == 0 && !device.host.is_empty() {
            candidates = discover::resolve(&device.host);
        }
    }
    Err(Fail::unreachable_at(if device.host.is_empty() { &device.name } else { &device.host }, &tried))
}

fn split_port(target: &str) -> (String, u16) {
    if let Some((h, p)) = target.rsplit_once(':') {
        if !h.contains(':') {
            if let Ok(p) = p.parse() {
                return (h.to_string(), p);
            }
        }
    }
    (target.to_string(), DEFAULT_PORT)
}

fn short_name(host: &str) -> String { host.trim_end_matches('.').trim_end_matches(".local").to_string() }

/// A device reached over the pinned connection with an approved token.
struct Session {
    device: Device,
    address: String,
    grant: Grant,
}

impl Session {
    /// One call with the approval; exit 2 when the device does not answer.
    fn call(&self, method: &str, path: &str, body: Option<&Value>) -> Result<api::Response> {
        self.grant.call(method, path, body).map_err(|_| Fail::unreachable(&self.device.name))
    }

    /// One GET that must answer 200.
    fn read(&self, path: &str, what: &str) -> Result<Value> {
        let r = self.call("GET", path, None)?;
        if r.status != 200 {
            return Err(Fail::general(format!("{what} failed ({}: {})", r.status, r.error_code())));
        }
        Ok(r.body)
    }
}

/// Reaches the device and has the owner allow `scope` in Stephania Connect.
fn open(given: Option<&str>, scope: Scope) -> Result<Session> {
    match target(given)? {
        Target::Known(mut device) => {
            let (client, address) = connect(&mut device)?;
            let grant = approval::request(client, scope, &device.name).map_err(refused)?;
            Ok(Session { device, address, grant })
        }
        Target::New { label, host, addresses, port } => {
            let (address, ca_pem) = addresses.iter()
                .find_map(|a| api::fetch_ca_unverified(a, port).ok().map(|pem| (a.clone(), pem)))
                .ok_or_else(|| Fail::unreachable_at(&label, &addresses))?;
            let der = api::pem_to_der(&ca_pem).ok_or_else(|| Fail::general("the device sent no certificate"))?;
            let seen = api::sha256_hex(&der);
            let client = api::Client::new(&ca_pem, &address, port).map_err(Fail::general)?;
            forget_stale_pin();
            let grant = approval::first_contact(client, scope, &label, &seen, pin_from_connect).map_err(refused)?;
            let name = if host.is_empty() { address.clone() } else { short_name(&host) };
            let mut all_addresses = vec![address.clone()];
            all_addresses.extend(addresses.into_iter().filter(|a| *a != address && a.parse::<std::net::IpAddr>().is_ok()));
            let device = Device { name, host, addresses: all_addresses, port, ca_sha256: seen, ca_pem };
            store::upsert_device(device.clone()).map_err(Fail::general)?;
            eprintln!("{} is now known as '{}'.", label, device.name);
            Ok(Session { device, address, grant })
        }
    }
}

/// macOS shares the iPhone's clipboard (Universal Clipboard).
fn clipboard() -> Option<String> {
    if !cfg!(target_os = "macos") { return None; }
    let out = std::process::Command::new("/usr/bin/pbpaste").output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

fn clear_clipboard() {
    if !cfg!(target_os = "macos") { return; }
    if let Ok(mut child) = std::process::Command::new("/usr/bin/pbcopy").stdin(std::process::Stdio::piped()).spawn() {
        drop(child.stdin.take());
        let _ = child.wait();
    }
}

/// A pin left from an earlier first contact must not answer this one.
fn forget_stale_pin() {
    if clipboard().as_deref().and_then(approval::parse_pin).is_some() { clear_clipboard(); }
}

/// The pin Connect copies when the owner allows a first contact: from the
/// shared clipboard on a Mac at a terminal, otherwise pasted on stdin.
fn pin_from_connect(until: Instant) -> std::result::Result<String, Refused> {
    if cfg!(target_os = "macos") && std::io::stdin().is_terminal() {
        while Instant::now() < until {
            if let Some(pin) = clipboard().as_deref().and_then(approval::parse_pin) {
                clear_clipboard();
                return Ok(pin);
            }
            std::thread::sleep(Duration::from_millis(500));
        }
        return Err(Refused::TimedOut);
    }
    let line = read_line("Allow it in Stephania Connect, then paste the line it copied: ").map_err(|Fail(_, e)| Refused::Device(e))?;
    approval::parse_pin(&line).ok_or(Refused::NotAPin)
}

// --- Commands ---------------------------------------------------------------

fn devices() -> Result<()> {
    let all = store::load_devices().map_err(Fail::general)?;
    if all.is_empty() {
        println!("No devices yet. Any command finds one on the LAN, e.g. 'stephctl metrics'.");
        return Ok(());
    }
    for d in all {
        let host = if d.host.is_empty() { "-" } else { &d.host };
        println!("{}  {}  {}:{}", d.name, host, d.addresses.first().map(String::as_str).unwrap_or("-"), d.port);
    }
    Ok(())
}

fn forget(given: &str) -> Result<()> {
    let Target::Known(device) = target(Some(given))? else {
        return Err(Fail::general(format!("{given} is not known")));
    };
    store::remove_device(&device.name).map_err(Fail::general)?;
    eprintln!("Forgot {} (its pinned certificate).", device.name);
    Ok(())
}

/// A device argument that no metric name can be: `<host>.local` or an
/// address, each with an optional `:port`.
fn device_like(t: &str) -> bool {
    let (host, _) = split_port(t.trim_end_matches('.'));
    host.ends_with(".local") || host.parse::<std::net::IpAddr>().is_ok()
}

/// `metrics [<device>] [<names>]`: one argument is a device if it names a
/// known one or looks like one (device_like), metric names otherwise.
fn metrics_args(o: &Opts) -> Result<(Option<&str>, Option<Vec<String>>)> {
    let known = |t: &str| store::load_devices().unwrap_or_default().iter().any(|d| matches(d, t));
    match o.positional.as_slice() {
        [] => Ok((None, None)),
        [one] if known(one) || device_like(one) => Ok((Some(one.as_str()), None)),
        [one] => telemetry::metric_names(one).map(|names| (None, Some(names)))
            .map_err(|e| Fail::general(format!("{one} is neither a known device nor metric names: {e}"))),
        [device, names] => Ok((Some(device.as_str()), Some(telemetry::metric_names(names).map_err(Fail::general)?))),
        _ => Err(Fail::general(format!("too many arguments\n{USAGE}"))),
    }
}

/// Current values, or a summary of the history of the named metrics;
/// with `--watch` again every 2 s until interrupted (one approval).
fn metrics(o: &Opts) -> Result<()> {
    let (given, names) = metrics_args(o)?;
    if o.range.is_some() && names.is_none() {
        return Err(Fail::general("--range needs metric names: stephctl metrics <name>[,<name>…] --range 1h"));
    }
    let range = o.range.unwrap_or(telemetry::Range::H1);
    let s = open(given, Scope::Status)?;
    let tty = std::io::stdout().is_terminal();
    loop {
        let text = match &names {
            None => {
                let current = s.read("/api/v1/telemetry", "reading the metrics")?;
                if o.json { format!("{current:#}\n") } else { telemetry::current(&current) }
            }
            Some(names) => {
                let path = format!("/api/v1/telemetry/series?metrics={}&range={}", names.join(","), range.as_str());
                let series = s.read(&path, "reading the history")?;
                if o.json {
                    format!("{series:#}\n")
                } else {
                    let current = s.read("/api/v1/telemetry", "reading the metrics")?;
                    telemetry::summary(&series, &current, names, range.as_str()).map_err(Fail::general)?
                }
            }
        };
        if !o.watch {
            print!("{text}");
            return Ok(());
        }
        if tty {
            // Clear the screen and go home; piped output gets a blank line.
            print!("\x1b[2J\x1b[H{text}");
        } else {
            println!("{text}");
        }
        let _ = std::io::stdout().flush();
        std::thread::sleep(Duration::from_secs(2));
    }
}

/// The activity log, newest first.
fn activity(given: Option<&str>, o: &Opts) -> Result<()> {
    let s = open(given, Scope::Status)?;
    let limit = o.limit.unwrap_or(100);
    let path = match &o.kind {
        Some(kind) => format!("/api/v1/activity?limit={limit}&kind={kind}"),
        None => format!("/api/v1/activity?limit={limit}"),
    };
    let body = s.read(&path, "reading the activity log")?;
    print!("{}", if o.json { format!("{body:#}\n") } else { telemetry::activity(&body) });
    Ok(())
}

/// This stephctl and the latest release (devices: stephctl update device --check).
fn version() -> Result<()> {
    match release::latest() {
        Ok(l) if release::newer(&l, release::VERSION) => println!("stephctl {}  (update: {l}, stephctl update stephctl)", release::VERSION),
        Ok(_) => println!("stephctl {}  (latest)", release::VERSION),
        Err(e) => println!("stephctl {}  (latest release unknown: {e})", release::VERSION),
    }
    Ok(())
}

/// `update [stephctl | device [<device>]]`: stephctl first, so a newer
/// device is never driven by an older stephctl.
fn update(o: &Opts) -> Result<()> {
    let (cli, devices) = match o.positional.as_slice() {
        [] => (true, None),
        [t] if t == "stephctl" => (true, Some(vec![])),
        [t] if t == "device" => (false, None),
        [t, name] if t == "device" => (false, Some(vec![name.clone()])),
        _ => return Err(Fail::general(format!("update what? stephctl, or device [<device>]\n{USAGE}"))),
    };
    if o.no_wait && devices.as_ref().is_some_and(Vec::is_empty) {
        return Err(Fail::general("--no-wait belongs to 'stephctl update device'"));
    }
    if cli {
        update_stephctl(o.check)?;
        if !o.check && devices.is_none() {
            // Run the device part with the new program, which may know more.
            let exe = std::env::current_exe().map_err(|e| Fail::general(e.to_string()))?;
            let mut cmd = std::process::Command::new(exe);
            cmd.args(["update", "device"]);
            if o.no_wait { cmd.arg("--no-wait"); }
            let ok = cmd.status().map_err(|e| Fail::general(e.to_string()))?.success();
            return if ok { Ok(()) } else { Err(Fail::general("updating the device failed")) };
        }
    }
    match devices {
        Some(names) if names.is_empty() => Ok(()),
        Some(names) => update_device(Some(names[0].as_str()), o),
        None => {
            let all = store::load_devices().map_err(Fail::general)?;
            if all.is_empty() {
                return if cli { Ok(()) } else { update_device(None, o) };
            }
            for d in all { update_device(Some(d.name.as_str()), o)?; }
            Ok(())
        }
    }
}

fn update_stephctl(check: bool) -> Result<()> {
    let latest = release::latest().map_err(|e| Fail::general(format!("cannot look up the latest release: {e}")))?;
    if !release::newer(&latest, release::VERSION) {
        println!("stephctl {} is the latest", release::VERSION);
        return Ok(());
    }
    if check {
        println!("stephctl {} → {latest} available (stephctl update stephctl)", release::VERSION);
        return Ok(());
    }
    println!("Updating stephctl {} → {latest}…", release::VERSION);
    let path = release::install(&latest).map_err(Fail::general)?;
    println!("stephctl {latest} installed at {}", path.display());
    Ok(())
}

/// The device's software (docs/UPDATE.md "Updating from the network").
fn update_device(given: Option<&str>, o: &Opts) -> Result<()> {
    let s = open(given, Scope::Update)?;
    let path = if o.check { "/api/v1/system/update/check" } else { "/api/v1/system/update" };
    let r = s.call("POST", path, None)?;
    match r.status {
        202 => {}
        409 => eprintln!("An update or check is already running on {}; following it.", s.device.name),
        _ => return Err(Fail::general(format!("{} did not start the update ({}: {})", s.device.name, r.status, r.error_code()))),
    }
    if o.no_wait {
        println!("Started on {}. Stephania Connect shows its progress (Software update).", s.device.name);
        return Ok(());
    }
    follow(&s, o.check)
}

/// Prints each new state until the check ends, the update fails, or the
/// device is back on the new version (at most 20 minutes in all). The
/// first answers may still be the previous state: the device starts the
/// job a moment after accepting it. The approval outlives the restart.
fn follow(s: &Session, check: bool) -> Result<()> {
    let deadline = Instant::now() + Duration::from_secs(20 * 60);
    let (mut last, mut polls, mut started, mut restarting) = (String::new(), 0u32, false, false);
    while Instant::now() < deadline {
        std::thread::sleep(Duration::from_secs(2));
        let u = match s.read("/api/v1/system/update", "reading the update state") {
            Ok(u) => u,
            // Unreachable while it restarts into the new version.
            Err(Fail(2, _)) if restarting => continue,
            Err(e) => return Err(e),
        };
        polls += 1;
        let line = device::line(&u);
        if line != last {
            println!("{line}");
            last = line;
        }
        let st = u["state"].as_str().unwrap_or("");
        started |= device::active(st);
        restarting |= st == "rebooting";
        let settled = started || polls >= 3;
        match st {
            "failed" if settled => return Err(Fail::general("the update did not finish")),
            "up_to_date" if restarting || settled => return Ok(()),
            "available" if check && settled => return Ok(()),
            _ => {}
        }
    }
    Err(Fail::general(format!("no result after 20 minutes ({}); Stephania Connect shows the state (Software update)", s.device.name)))
}

/// A window and a certificate for one `ssh`/`scp` run.
struct Access {
    user: String,
    port: u16,
    certificate: String,
    host_ca: String,
}

impl Access {
    /// What the device sent ends up in the ssh/scp command line and in
    /// known_hosts: accept only the expected shapes, so a compromised
    /// device cannot pass options to the local OpenSSH client.
    fn checked(self, user_from_env: bool) -> Result<Self> {
        if !user_from_env && !matches!(self.user.as_str(), "maint" | "root") {
            return Err(Fail::general("the device named an unexpected login user; refusing to connect"));
        }
        if !key_line(&self.host_ca, "ssh-ed25519") || !key_line(&self.certificate, "ssh-ed25519-cert-v01@openssh.com") {
            return Err(Fail::general("the device sent a malformed certificate or host CA; refusing to connect"));
        }
        Ok(self)
    }
}

/// A POSIX-style login name (also what STEPHCTL_SSH_USER may name).
fn login_name(u: &str) -> bool {
    let mut b = u.bytes();
    (1..=32).contains(&u.len()) && b.next().is_some_and(|c| c.is_ascii_lowercase() || c == b'_')
        && b.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, b'_' | b'-'))
}

/// `<kind> <base64> [comment]` on one line, comment without control characters.
fn key_line(line: &str, kind: &str) -> bool {
    let Some(rest) = line.strip_prefix(kind).and_then(|r| r.strip_prefix(' ')) else { return false };
    let (blob, comment) = rest.split_once(' ').unwrap_or((rest, ""));
    !blob.is_empty() && blob.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'/' | b'='))
        && comment.chars().all(|c| !c.is_control())
}

/// Opens the window the approval covers (Connect sent the code with it)
/// and has `key` certified.
fn access(s: &Session, root: bool, key: &sshkey::Key) -> Result<Access> {
    let r = s.call("POST", "/api/v1/maintenance/window", None)?;
    let window_id = match (r.status, r.error_code()) {
        (201, _) => r.body["window_id"].as_str().unwrap_or_default().to_string(),
        (401, _) => return Err(Fail(4, "the device did not accept the code Stephania Connect sent (is the phone's clock right?); run it again".into())),
        (429, _) => return Err(Fail(4, format!("too many refused codes, try again in {} s", r.retry_after.unwrap_or(60)))),
        (409, _) => return Err(Fail(4, format!("{}: another maintenance window is open or this approval was used", r.error_code()))),
        (503, code) => return Err(Fail::general(format!("the device could not open maintenance ({code})"))),
        (st, code) => return Err(Fail::general(format!("opening the window failed ({st}: {code})"))),
    };
    if (r.body["root"] == serde_json::json!(true)) != root {
        return Err(Fail::general("the device opened another kind of window than asked; refusing"));
    }
    let r = s.call("POST", "/api/v1/maintenance/certificate",
        Some(&serde_json::json!({"window_id": window_id, "public_key": key.public_line(&format!("stephctl@{}", s.device.name))})))?;
    if r.status != 200 {
        return Err(Fail(4, format!("certificate request failed ({}: {})", r.status, r.error_code())));
    }
    let port = std::env::var("STEPHCTL_SSH_PORT").ok().and_then(|p| p.parse().ok()).or_else(|| r.body["port"].as_u64().map(|p| p as u16)).unwrap_or(22);
    let user = match std::env::var("STEPHCTL_SSH_USER").ok().filter(|u| !u.is_empty()) {
        Some(u) if login_name(&u) => u,
        Some(_) => return Err(Fail::general("STEPHCTL_SSH_USER is not a valid login name")),
        None => r.body["user"].as_str().unwrap_or("maint").to_string(),
    };
    Access {
        user,
        port,
        certificate: r.body["certificate"].as_str().unwrap_or_default().to_string(),
        host_ca: r.body["host_ca"].as_str().unwrap_or_default().to_string(),
    }.checked(std::env::var("STEPHCTL_SSH_USER").is_ok_and(|u| !u.is_empty()))
}

/// A 0700 directory for the key, the certificate and `known_hosts`;
/// overwritten and removed on drop.
struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Result<Self> {
        let mut random = [0u8; 8];
        ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut random).map_err(|_| Fail::general("random source failed"))?;
        let dir = std::env::temp_dir().join(format!("stephctl-{}", random.iter().map(|b| format!("{b:02x}")).collect::<String>()));
        #[cfg(unix)]
        let builder = {
            let mut b = std::fs::DirBuilder::new();
            std::os::unix::fs::DirBuilderExt::mode(&mut b, 0o700);
            b
        };
        #[cfg(not(unix))]
        let builder = std::fs::DirBuilder::new();
        builder.create(&dir).map_err(|e| Fail::general(format!("{}: {e}", dir.display())))?;
        Ok(Self(dir))
    }

    fn write(&self, name: &str, text: &str) -> Result<PathBuf> {
        let path = self.0.join(name);
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        options.open(&path).and_then(|mut f| f.write_all(text.as_bytes())).map_err(|e| Fail::general(format!("{}: {e}", path.display())))?;
        Ok(path)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        if let Ok(entries) = std::fs::read_dir(&self.0) {
            for e in entries.flatten() {
                if let Ok(meta) = e.metadata() {
                    let _ = std::fs::write(e.path(), vec![0u8; meta.len() as usize]);
                }
                let _ = std::fs::remove_file(e.path());
            }
        }
        let _ = std::fs::remove_dir(&self.0);
    }
}

fn find_program(name: &str) -> Option<PathBuf> {
    let exe = if cfg!(windows) { format!("{name}.exe") } else { name.to_string() };
    std::env::split_paths(&std::env::var_os("PATH")?).map(|p| p.join(&exe)).find(|p| p.is_file())
}

/// The options both `ssh` and `scp` get: only this key and certificate,
/// no agent, and the device's host CA as the only trusted host key.
fn ssh_options(scratch: &Scratch, device: &Device, address: &str, a: &Access, key_pem: &str) -> Result<Vec<String>> {
    let id = scratch.write("id", key_pem)?;
    let cert = scratch.write("id-cert.pub", &format!("{}\n", a.certificate))?;
    let alias = if device.host.is_empty() { address.to_string() } else { device.host.clone() };
    let mut names = vec![alias.clone()];
    names.extend(device.addresses.iter().filter(|n| **n != alias).cloned());
    let known_hosts = scratch.write("known_hosts", &format!("@cert-authority {} {}\n", names.join(","), a.host_ca))?;
    let null = if cfg!(windows) { "NUL" } else { "/dev/null" };
    Ok(vec![
        "-F".into(), null.into(),
        "-o".into(), "IdentitiesOnly=yes".into(),
        "-o".into(), "IdentityAgent=none".into(),
        "-o".into(), format!("IdentityFile={}", id.display()),
        "-o".into(), format!("CertificateFile={}", cert.display()),
        "-o".into(), format!("UserKnownHostsFile={}", known_hosts.display()),
        "-o".into(), format!("GlobalKnownHostsFile={null}"),
        "-o".into(), "StrictHostKeyChecking=yes".into(),
        "-o".into(), format!("HostKeyAlias={alias}"),
        "-o".into(), "ConnectTimeout=10".into(),
    ])
}

fn host_for_ssh(address: &str) -> String {
    if address.contains(':') { format!("[{address}]") } else { address.to_string() }
}

/// Has the owner allow a maintenance (or root) session, opens its window,
/// gets a certificate, runs `program` with the options plus
/// `tail(user, address)`, and closes the window afterwards.
fn with_access(given: Option<&str>, o: &Opts, program: &str, port_flag: &str, tail: impl FnOnce(&str, &str) -> Vec<String>) -> Result<ExitCode> {
    let bin = find_program(program).ok_or(Fail(6, "OpenSSH client not found in PATH".into()))?;
    let s = open(given, if o.root { Scope::MaintenanceRoot } else { Scope::Maintenance })?;
    let key = sshkey::Key::generate().map_err(Fail::general)?;
    let a = access(&s, o.root, &key)?;
    let mut pem = key.private_pem(&format!("stephctl@{}", s.device.name)).map_err(Fail::general)?;
    drop(key);
    let scratch = Scratch::new()?;
    let options = ssh_options(&scratch, &s.device, &s.address, &a, &pem);
    // SAFETY: zeroing ASCII bytes keeps the String valid UTF-8.
    unsafe { pem.as_bytes_mut().fill(b'0') };
    let mut args = options?;
    args.push(port_flag.into());
    args.push(a.port.to_string());
    args.extend(tail(&a.user, &s.address));
    let status = std::process::Command::new(&bin).args(&args).status().map_err(|e| Fail(6, format!("{}: {e}", bin.display())));
    drop(scratch);
    let _ = s.call("DELETE", "/api/v1/maintenance/window", None);
    Ok(ExitCode::from(status?.code().unwrap_or(1).clamp(0, 255) as u8))
}

fn ssh(given: Option<&str>, o: &Opts) -> Result<ExitCode> {
    let remote = o.remote.clone();
    with_access(given, o, "ssh", "-p", move |user, address| {
        // "--" before the destination: nothing after it is an option.
        let mut tail = vec!["-l".to_string(), user.to_string(), "--".into(), address.to_string()];
        tail.extend(remote);
        tail
    })
}

/// `device:path`, `<name>:path` (a known device) or a local path.
fn remote_part<'a>(arg: &'a str, all: &[Device]) -> Option<(Option<&'a str>, &'a str)> {
    let (prefix, path) = arg.split_once(':')?;
    if Path::new(arg).exists() || (cfg!(windows) && prefix.len() == 1) {
        return None;
    }
    if prefix == "device" || prefix.is_empty() {
        return Some((None, path));
    }
    all.iter().any(|d| d.name.eq_ignore_ascii_case(prefix) || short_name(&d.host).eq_ignore_ascii_case(prefix)).then_some((Some(prefix), path))
}

fn cp(o: &Opts) -> Result<ExitCode> {
    if o.positional.len() < 2 {
        return Err(Fail::general(format!("cp needs a source and a destination\n{USAGE}")));
    }
    let all = store::load_devices().map_err(Fail::general)?;
    let parts: Vec<_> = o.positional.iter().map(|a| remote_part(a, &all)).collect();
    let targets: Vec<Option<&str>> = parts.iter().flatten().map(|(d, _)| *d).collect();
    if targets.is_empty() {
        return Err(Fail::general("one side must be on the device (device:path)"));
    }
    if targets.windows(2).any(|w| w[0] != w[1]) {
        return Err(Fail::general("copy to or from one device at a time"));
    }
    let positional = o.positional.clone();
    let last = positional.len() - 1;
    with_access(targets[0], o, "scp", "-P", move |user, address| {
        let host = host_for_ssh(address);
        // Legacy SCP protocol: the device's sshd has no SFTP subsystem.
        // "--": no local or remote name is read as an option.
        let mut tail = vec!["-O".to_string(), "--".to_string()];
        for (i, (arg, part)) in positional.iter().zip(parts).enumerate() {
            tail.push(match part {
                Some((_, path)) => {
                    let path = if path.is_empty() && i == last { INBOX } else { path };
                    format!("{user}@{host}:{path}")
                }
                None => arg.clone(),
            });
        }
        tail
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn options_and_remote_command() {
        let args: Vec<String> = ["dev", "--root", "--", "steph", "status"].iter().map(|s| s.to_string()).collect();
        let o = parse(&args).ok().unwrap();
        assert_eq!(o.positional, ["dev"]);
        assert!(o.root);
        assert_eq!(o.remote, ["steph", "status"]);
    }

    #[test]
    fn credentials_options_are_gone() {
        let args = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        for gone in ["--code", "--username", "--password-stdin", "--trust", "--keep-window", "--revoke", "--close"] {
            assert!(parse(&args(&[gone, "x"])).is_err(), "{gone}");
        }
    }

    #[test]
    fn observability_options_are_checked_before_any_request() {
        let args = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let o = parse(&args(&["cpu.percent", "--range", "24h", "--watch", "--json"])).ok().unwrap();
        assert_eq!(o.range, Some(telemetry::Range::H24));
        assert!(o.watch && o.json);
        let o = parse(&args(&["--kind", "maintenance.", "--limit", "20"])).ok().unwrap();
        assert_eq!((o.kind.as_deref(), o.limit), (Some("maintenance."), Some(20)));
        let refused: [&[&str]; 5] = [&["--range", "2h"], &["--limit", "0"], &["--limit", "1001"], &["--kind", "Maint"], &["--range"]];
        for bad in refused {
            assert!(parse(&args(bad)).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn device_supplied_fields_are_checked() {
        let a = |user: &str, cert: &str, ca: &str| Access { user: user.into(), port: 22, certificate: cert.into(), host_ca: ca.into() };
        let cert = "ssh-ed25519-cert-v01@openssh.com AAAAIHNzaA== stephania";
        let ca = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5 stephania-host-ca";
        assert!(a("maint", cert, ca).checked(false).is_ok());
        assert!(a("root", cert, ca).checked(false).is_ok());
        for user in ["-oProxyCommand=sh -c 'x' #", "maint@evil", "admin", ""] {
            assert!(a(user, cert, ca).checked(false).is_err(), "{user:?}");
        }
        assert!(a("runner", cert, ca).checked(true).is_ok(), "a local override for tests");
        assert!(a("maint", cert, "ssh-ed25519 AAAA\n@cert-authority * ssh-ed25519 BBBB").checked(false).is_err());
        assert!(a("maint", cert, "ssh-rsa AAAA").checked(false).is_err());
        assert!(a("maint", "ssh-ed25519-cert-v01@openssh.com AA AA\rx", ca).checked(false).is_err());
        assert!(login_name("maint") && login_name("_ci-runner1") && !login_name("-o") && !login_name("Maint") && !login_name("a b"));
    }

    #[test]
    fn host_and_port() {
        assert_eq!(split_port("stephania-1.local:9443"), ("stephania-1.local".into(), 9443));
        assert_eq!(split_port("10.0.0.2"), ("10.0.0.2".into(), DEFAULT_PORT));
        assert_eq!(split_port("fe80::1"), ("fe80::1".into(), DEFAULT_PORT));
        assert_eq!(short_name("stephania-8f21.local"), "stephania-8f21");
    }

    #[test]
    fn a_new_device_is_not_a_metric() {
        for d in ["10.213.0.1:53245", "192.168.0.229", "stephania-0e5a.local", "stephania-0e5a.local:9443", "fe80::1"] {
            assert!(device_like(d), "{d}");
        }
        for m in ["cpu.percent", "mem.used_percent,cpu.percent", "stephania-0e5a"] {
            assert!(!device_like(m), "{m}");
        }
    }

    #[test]
    fn copy_targets() {
        let d = Device { name: "hall-a".into(), host: "stephania-8f21.local".into(), addresses: vec![], port: 9443, ca_sha256: String::new(), ca_pem: String::new() };
        let all = vec![d];
        assert_eq!(remote_part("device:/tmp/x", &all), Some((None, "/tmp/x")));
        assert_eq!(remote_part("hall-a:", &all), Some((Some("hall-a"), "")));
        assert_eq!(remote_part("stephania-8f21:/var/log", &all), Some((Some("stephania-8f21"), "/var/log")));
        assert_eq!(remote_part("bundle.raucb", &all), None);
        assert_eq!(remote_part("other:/x", &all), None);
    }

    #[test]
    fn every_refusal_says_what_to_do() {
        assert_eq!(refused(Refused::OtherDevice).0, 3, "an impostor is a pin failure");
        assert_eq!(refused(Refused::NotAPin).0, 3);
        for r in [Refused::Denied, Refused::Conflict, Refused::TimedOut] {
            assert_eq!(refused(r).0, 5);
        }
    }
}
