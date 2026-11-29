//! The claim confirmation blink (contracts/ble-protocol.md, "Device
//! identity"): after a claim the device blinks its activity LED as many
//! times as the claim's blink code says, and Connect asks the person how
//! many blinks they saw before it sends a Wi-Fi password. A rogue BLE
//! peripheral cannot make the LED of the device in front of the person
//! blink.
//!
//! The LED is a Linux LED class device (`/sys/class/leds/<name>`): on the
//! Raspberry Pi the green activity LED, `ACT` (`led0` on older kernels).
//! The image's udev rule (systemd/stephania-led.rules) lets the
//! stephania-provision group write its `trigger` and `brightness` and
//! nothing else. Without an LED, blinking is a no-op with a log line.
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

pub trait Indicator: Send {
    /// Starts blinking `count` times in the background. Returns whether
    /// there is an LED to blink.
    fn blink(&self, count: u8) -> bool;
}

/// No LED: logs instead.
pub struct NoLed;

impl Indicator for NoLed {
    fn blink(&self, count: u8) -> bool {
        eprintln!("stephania-provision: no activity LED configured; the claim blink code ({count}) is not shown");
        false
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Timing {
    pub on: Duration,
    pub off: Duration,
    /// Dark before the first and after the last blink, so the count has a
    /// clear start and end even while the LED normally flickers.
    pub pause: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Self { on: Duration::from_millis(400), off: Duration::from_millis(400), pause: Duration::from_millis(1500) }
    }
}

/// An LED class device.
pub struct SysfsLed {
    dir: PathBuf,
    timing: Timing,
    busy: Arc<AtomicBool>,
}

impl SysfsLed {
    pub fn new(dir: PathBuf, timing: Timing) -> Self {
        Self { dir, timing, busy: Arc::new(AtomicBool::new(false)) }
    }

    /// `STEPHANIA_LED`: `auto` (default: `ACT`, then `led0`), `none`, an LED
    /// name under /sys/class/leds, or an absolute path to its directory.
    pub fn from_spec(spec: &str, leds: &Path) -> Option<Self> {
        let dir = match spec {
            "none" => return None,
            "" | "auto" => ["ACT", "led0"].iter().map(|n| leds.join(n)).find(|d| d.join("brightness").exists())?,
            s if s.starts_with('/') => PathBuf::from(s),
            name if !name.contains('/') && !name.starts_with('.') => leds.join(name),
            _ => return None,
        };
        Some(Self::new(dir, Timing::default()))
    }

    pub fn dir(&self) -> &Path { &self.dir }
}

/// The selected entry of a `trigger` file (`none [mmc0] timer` -> `mmc0`).
pub fn current_trigger(text: &str) -> Option<&str> {
    text.split_whitespace().find_map(|t| t.strip_prefix('[').and_then(|t| t.strip_suffix(']')))
}

/// Plays the blink sequence on `dir` through `write(file, value)` and
/// `sleep`, then restores the previous trigger.
pub fn play(dir: &Path, count: u8, t: Timing, write: &mut dyn FnMut(&Path, &str) -> std::io::Result<()>, sleep: &mut dyn FnMut(Duration)) -> std::io::Result<()> {
    let trigger = dir.join("trigger");
    let brightness = dir.join("brightness");
    let previous = std::fs::read_to_string(&trigger).ok().and_then(|t| current_trigger(&t).map(str::to_owned));
    let on = std::fs::read_to_string(dir.join("max_brightness")).ok().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty() && s != "0")
        .unwrap_or_else(|| "1".into());
    write(&trigger, "none")?;
    let result = (|| {
        write(&brightness, "0")?;
        sleep(t.pause);
        for _ in 0..count {
            write(&brightness, &on)?;
            sleep(t.on);
            write(&brightness, "0")?;
            sleep(t.off);
        }
        sleep(t.pause);
        Ok(())
    })();
    // Hand the LED back to the kernel even if a write failed.
    write(&trigger, previous.as_deref().unwrap_or("none"))?;
    result
}

impl Indicator for SysfsLed {
    fn blink(&self, count: u8) -> bool {
        if !self.dir.join("brightness").exists() {
            eprintln!("stephania-provision: activity LED {} not found; the claim blink code ({count}) is not shown", self.dir.display());
            return false;
        }
        // A sequence already playing shows the same code.
        if self.busy.swap(true, Ordering::SeqCst) {
            return true;
        }
        let (dir, timing, busy) = (self.dir.clone(), self.timing, self.busy.clone());
        std::thread::spawn(move || {
            let mut write = |p: &Path, v: &str| std::fs::write(p, v);
            if let Err(e) = play(&dir, count, timing, &mut write, &mut std::thread::sleep) {
                eprintln!("stephania-provision: cannot blink {}: {e}", dir.display());
            }
            busy.store(false, Ordering::SeqCst);
        });
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fake_led() -> PathBuf {
        let mut b = [0u8; 8];
        ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut b).unwrap();
        let d = std::env::temp_dir().join(format!("stephania-led-{}-{:x}", std::process::id(), u64::from_le_bytes(b)));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("trigger"), "none [mmc0] timer heartbeat\n").unwrap();
        std::fs::write(d.join("brightness"), "0\n").unwrap();
        std::fs::write(d.join("max_brightness"), "1\n").unwrap();
        d
    }

    #[test]
    fn plays_the_count_and_restores_the_trigger() {
        let dir = fake_led();
        let mut writes = Vec::new();
        let mut slept = Duration::ZERO;
        play(&dir, 4, Timing::default(), &mut |p, v| { writes.push((p.file_name().unwrap().to_string_lossy().into_owned(), v.to_owned())); Ok(()) },
            &mut |d| slept += d).unwrap();
        assert_eq!(writes.first().unwrap(), &("trigger".to_string(), "none".to_string()));
        assert_eq!(writes.last().unwrap(), &("trigger".to_string(), "mmc0".to_string()), "the kernel trigger comes back");
        assert_eq!(writes.iter().filter(|(f, v)| f == "brightness" && v == "1").count(), 4);
        assert_eq!(slept, Duration::from_millis(1500 * 2 + 800 * 4));
        // A failed write still restores the trigger.
        let mut n = 0;
        let mut last = String::new();
        let err = play(&dir, 3, Timing::default(), &mut |p, v| {
            n += 1;
            last = format!("{}={v}", p.file_name().unwrap().to_string_lossy());
            if n == 3 { Err(std::io::Error::other("busy")) } else { Ok(()) }
        }, &mut |_| {});
        assert!(err.is_err());
        assert_eq!(last, "trigger=mmc0");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn blinks_a_real_led_directory_in_the_background() {
        let dir = fake_led();
        let led = SysfsLed::new(dir.clone(), Timing { on: Duration::from_millis(1), off: Duration::from_millis(1), pause: Duration::from_millis(1) });
        assert!(led.blink(2));
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while led.busy.load(Ordering::SeqCst) { assert!(std::time::Instant::now() < deadline); std::thread::sleep(Duration::from_millis(5)); }
        assert_eq!(std::fs::read_to_string(dir.join("trigger")).unwrap(), "mmc0");
        assert_eq!(std::fs::read_to_string(dir.join("brightness")).unwrap(), "0");
        assert!(!SysfsLed::new(dir.join("missing"), Timing::default()).blink(2), "no LED: reported, not an error");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn finds_the_activity_led() {
        let leds = fake_led();
        assert!(SysfsLed::from_spec("auto", &leds).is_none());
        std::fs::create_dir_all(leds.join("led0")).unwrap();
        std::fs::write(leds.join("led0/brightness"), "0").unwrap();
        assert_eq!(SysfsLed::from_spec("auto", &leds).unwrap().dir(), leds.join("led0"));
        std::fs::create_dir_all(leds.join("ACT")).unwrap();
        std::fs::write(leds.join("ACT/brightness"), "0").unwrap();
        assert_eq!(SysfsLed::from_spec("", &leds).unwrap().dir(), leds.join("ACT"));
        assert_eq!(SysfsLed::from_spec("PWR", &leds).unwrap().dir(), leds.join("PWR"));
        assert_eq!(SysfsLed::from_spec("/tmp/x", &leds).unwrap().dir(), Path::new("/tmp/x"));
        assert!(SysfsLed::from_spec("none", &leds).is_none());
        assert!(SysfsLed::from_spec("../x", &leds).is_none());
        assert_eq!(current_trigger("none [mmc0] timer"), Some("mmc0"));
        assert_eq!(current_trigger("[none] timer"), Some("none"));
        std::fs::remove_dir_all(leds).unwrap();
    }
}
