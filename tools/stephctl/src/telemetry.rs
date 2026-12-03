//! `stephctl metrics` and `stephctl activity` (docs/OBSERVABILITY.md): the
//! checks the control plane makes on their parameters, done locally so a
//! typo fails before the device is asked, and the formatting of what it
//! answers (units, the firmware throttling flags, summaries, sparklines,
//! aligned columns, local time).
use serde_json::Value;

/// History ranges the control plane keeps (`range` of /telemetry/series).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Range {
    M15,
    H1,
    H6,
    H24,
    D7,
    D30,
}

impl Range {
    const ALL: [Range; 6] = [Range::M15, Range::H1, Range::H6, Range::H24, Range::D7, Range::D30];

    pub fn as_str(self) -> &'static str {
        match self {
            Range::M15 => "15m",
            Range::H1 => "1h",
            Range::H6 => "6h",
            Range::H24 => "24h",
            Range::D7 => "7d",
            Range::D30 => "30d",
        }
    }

    pub fn parse(s: &str) -> Result<Self, String> {
        Self::ALL.into_iter().find(|r| r.as_str() == s)
            .ok_or_else(|| format!("--range must be one of {}", Self::ALL.map(Range::as_str).join(", ")))
    }
}

/// At most this many metrics per history request.
pub const MAX_METRICS: usize = 16;
/// The sparkline of a summary has at most this many characters.
pub const SPARK_WIDTH: usize = 60;
/// Firmware throttling flags (vcgencmd get_throttled), decoded to words.
pub const THROTTLED: &str = "cpu.throttled";

/// `^[a-z0-9_.-]{1,64}$`, as the control plane checks metric names.
fn metric_name(n: &str) -> bool {
    (1..=64).contains(&n.len()) && n.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, b'_' | b'.' | b'-'))
}

/// `a,b,c`: 1 to 16 metric names.
pub fn metric_names(arg: &str) -> Result<Vec<String>, String> {
    let names: Vec<String> = arg.split(',').map(str::to_string).collect();
    if names.len() > MAX_METRICS {
        return Err(format!("at most {MAX_METRICS} metric names at once"));
    }
    match names.iter().find(|n| !metric_name(n)) {
        Some(bad) => Err(format!("{bad:?} is not a metric name (up to 64 lower-case letters, digits, '_', '.', '-')")),
        None => Ok(names),
    }
}

/// An event name prefix: `^[a-z_.]{1,64}$`.
pub fn kind(arg: &str) -> Result<String, String> {
    if (1..=64).contains(&arg.len()) && arg.bytes().all(|c| c.is_ascii_lowercase() || matches!(c, b'_' | b'.')) {
        Ok(arg.to_string())
    } else {
        Err(format!("--kind needs an event name prefix such as maintenance. (lower-case letters, '_', '.'; up to 64), not {arg:?}"))
    }
}

/// How many activity entries: 1 to 1000.
pub fn limit(arg: &str) -> Result<u16, String> {
    arg.parse::<u16>().ok().filter(|n| (1..=1000).contains(n)).ok_or_else(|| format!("--limit must be a number from 1 to 1000, not {arg:?}"))
}

// --- Values -------------------------------------------------------------------

/// Whole numbers without decimals, others with two.
fn number(v: f64) -> String {
    if (v - v.round()).abs() < 1e-9 && v.abs() < 1e15 { format!("{v:.0}") } else { format!("{v:.2}") }
}

/// Bytes in B, KiB, MiB or GiB, with `suffix` (such as "/s") appended.
fn bytes(v: f64, suffix: &str) -> String {
    const UNITS: [&str; 4] = ["B", "KiB", "MiB", "GiB"];
    let mut x = v;
    let mut i = 0;
    while x.abs() >= 1024.0 && i < UNITS.len() - 1 {
        x /= 1024.0;
        i += 1;
    }
    if i == 0 { format!("{} B{suffix}", number(x.round())) } else { format!("{x:.1} {}{suffix}", UNITS[i]) }
}

const THROTTLE_FLAGS: [(u64, &str); 8] = [
    (0x1, "under-voltage"),
    (0x2, "frequency capped"),
    (0x4, "throttled"),
    (0x8, "soft temperature limit"),
    (0x1_0000, "under-voltage since boot"),
    (0x2_0000, "capped since boot"),
    (0x4_0000, "throttled since boot"),
    (0x8_0000, "soft temperature limit since boot"),
];

/// The firmware throttling flags in words; bits without a name in hex.
pub fn throttled(bits: u64) -> String {
    if bits == 0 {
        return "none".into();
    }
    let mut words: Vec<String> = THROTTLE_FLAGS.iter().filter(|(b, _)| bits & b != 0).map(|(_, w)| w.to_string()).collect();
    let known = THROTTLE_FLAGS.iter().map(|(b, _)| *b).fold(0u64, |a, b| a | b);
    if bits & !known != 0 {
        words.push(format!("{:#x}", bits & !known));
    }
    words.join(", ")
}

/// One value of metric `name` in its unit, for people.
pub fn value(name: &str, v: f64, unit: &str) -> String {
    if name == THROTTLED && v >= 0.0 && (v - v.round()).abs() < 1e-9 && v < 1e12 {
        return throttled(v.round() as u64);
    }
    match unit {
        "B" => bytes(v, ""),
        "B/s" => bytes(v, "/s"),
        "%" | "°C" => format!("{v:.1} {unit}"),
        "MHz" | "dBm" => format!("{v:.0} {unit}"),
        "" | "bits" => number(v),
        other => format!("{} {}", number(v), printable(other)),
    }
}

/// Text from the device without control characters (no terminal escapes).
pub(crate) fn printable(s: &str) -> String {
    s.chars().map(|c| if c.is_control() { '?' } else { c }).collect()
}

// --- History --------------------------------------------------------------------

const BARS: [char; 8] = ['▁', '▂', '▃', '▄', '▅', '▆', '▇', '█'];

/// One line of block characters, at most `width` long: consecutive values
/// are averaged when there are more than that.
pub fn sparkline(values: &[f64], width: usize) -> String {
    if values.is_empty() || width == 0 {
        return String::new();
    }
    let n = values.len();
    let buckets = n.min(width);
    let points: Vec<f64> = (0..buckets)
        .map(|i| {
            let part = &values[i * n / buckets..(i + 1) * n / buckets];
            part.iter().sum::<f64>() / part.len() as f64
        })
        .collect();
    let lo = points.iter().copied().fold(f64::INFINITY, f64::min);
    let hi = points.iter().copied().fold(f64::NEG_INFINITY, f64::max);
    let flat = hi - lo <= f64::EPSILON * hi.abs().max(1.0);
    points.iter()
        .map(|v| if flat { BARS[3] } else { BARS[((v - lo) / (hi - lo) * 7.0).round().clamp(0.0, 7.0) as usize] })
        .collect()
}

/// A metric over a range: `min`, `avg`, `max` and `last` of the averages,
/// `peak` the highest maximum.
#[derive(Debug, PartialEq)]
pub struct Summary {
    pub min: f64,
    pub avg: f64,
    pub max: f64,
    pub peak: f64,
    pub last: f64,
}

/// From `(average, maximum)` points, oldest first; none without points.
pub fn summarize(points: &[(f64, f64)]) -> Option<Summary> {
    let last = points.last()?.0;
    let averages = points.iter().map(|p| p.0);
    Some(Summary {
        min: averages.clone().fold(f64::INFINITY, f64::min),
        avg: averages.clone().sum::<f64>() / points.len() as f64,
        max: averages.fold(f64::NEG_INFINITY, f64::max),
        peak: points.iter().map(|p| p.1).fold(f64::NEG_INFINITY, f64::max),
        last,
    })
}

// --- Output ---------------------------------------------------------------------

/// Columns padded to the widest cell, two spaces apart; the last cell of a
/// row is not padded.
pub fn table(rows: &[Vec<String>]) -> String {
    let columns = rows.iter().map(Vec::len).max().unwrap_or(0);
    let widths: Vec<usize> = (0..columns)
        .map(|c| rows.iter().filter_map(|r| r.get(c)).map(|s| s.chars().count()).max().unwrap_or(0))
        .collect();
    let mut out = String::new();
    for row in rows {
        let mut line = String::new();
        for (c, cell) in row.iter().enumerate() {
            if c > 0 {
                line.push_str("  ");
            }
            line.push_str(cell);
            if c + 1 < row.len() {
                line.push_str(&" ".repeat(widths[c] - cell.chars().count()));
            }
        }
        out.push_str(line.trim_end());
        out.push('\n');
    }
    out
}

/// `GET /telemetry` as a table sorted by name.
pub fn current(body: &Value) -> String {
    let Some(metrics) = body["metrics"].as_object().filter(|m| !m.is_empty()) else {
        return "No metrics yet: the device samples every second, try again shortly.\n".into();
    };
    let mut entries: Vec<(&String, &Value)> = metrics.iter().collect();
    entries.sort_by_key(|e| e.0);
    let mut rows = vec![vec!["METRIC".to_string(), "VALUE".into(), "DESCRIPTION".into()]];
    for (name, m) in entries {
        let shown = m["value"].as_f64().map_or_else(|| "-".to_string(), |v| value(name, v, m["unit"].as_str().unwrap_or("")));
        rows.push(vec![printable(name), shown, printable(m["description"].as_str().unwrap_or(""))]);
    }
    let at = body["at"].as_i64().map(|t| format!("Sampled at {}\n", utc_time(t))).unwrap_or_default();
    at + &table(&rows)
}

/// `GET /telemetry/series` as one summary row per name; units come from
/// `current` (`GET /telemetry`). Names without data are an error naming
/// the metrics that have some.
pub fn summary(series: &Value, current: &Value, names: &[String], range: &str) -> Result<String, String> {
    let available: Vec<&str> = series["available"].as_array().map(|a| a.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
    let unknown: Vec<&str> = names.iter().map(String::as_str).filter(|n| !available.contains(n)).collect();
    if !unknown.is_empty() {
        let listed: Vec<String> = available.iter().map(|n| printable(n)).collect();
        return Err(format!("no data for {} (metrics with data: {})", unknown.join(", "), listed.join(", ")));
    }
    let mut rows = vec![["METRIC", "MIN", "AVG", "MAX", "PEAK", "LAST", "TREND"].map(String::from).to_vec()];
    for name in names {
        let unit = current["metrics"][name.as_str()]["unit"].as_str().unwrap_or("");
        let points: Vec<(f64, f64)> = series["series"][name.as_str()].as_array().into_iter().flatten()
            .filter_map(|p| Some((p.get(1)?.as_f64()?, p.get(2)?.as_f64()?)))
            .collect();
        let Some(s) = summarize(&points) else {
            rows.push(vec![name.clone(), "no data in this range".into()]);
            continue;
        };
        let f = |v: f64| value(name, v, unit);
        let averages: Vec<f64> = points.iter().map(|p| p.0).collect();
        rows.push(vec![name.clone(), f(s.min), f(s.avg), f(s.max), f(s.peak), f(s.last), sparkline(&averages, SPARK_WIDTH)]);
    }
    let step = series["step"].as_u64().map(|s| format!(", {s} s per point")).unwrap_or_default();
    Ok(format!("Last {range}{step}\n{}", table(&rows)))
}

/// `GET /activity`: local time, kind and the data as key=value pairs.
pub fn activity(body: &Value) -> String {
    let entries = body["entries"].as_array().map(Vec::as_slice).unwrap_or_default();
    if entries.is_empty() {
        return "No activity.\n".into();
    }
    let rows: Vec<Vec<String>> = entries.iter()
        .map(|e| vec![e["ts"].as_i64().map_or_else(|| "-".into(), utc_time), printable(e["kind"].as_str().unwrap_or("?")), compact(&e["data"])])
        .collect();
    table(&rows)
}

/// An object as `key=value` pairs; strings with spaces, quotes, `=` or
/// control characters and nested values as JSON.
pub fn compact(data: &Value) -> String {
    let scalar = |v: &Value| match v {
        Value::String(s) if !s.is_empty() && !s.chars().any(|c| c.is_whitespace() || c.is_control() || c == '"' || c == '=') => s.clone(),
        other => other.to_string(),
    };
    match data {
        Value::Object(m) => m.iter().map(|(k, v)| format!("{}={}", printable(k), scalar(v))).collect::<Vec<_>>().join(" "),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

// --- Time -----------------------------------------------------------------------

/// Unix time as `YYYY-MM-DD HH:MM:SSZ` (UTC). The standard library has no
/// time zones, and a hand-written C binding for one would need unsafe code
/// that depends on each platform's struct layout.
pub fn utc_time(ts: i64) -> String {
    format!("{}Z", civil(ts))
}

/// Seconds since 1970 as a proleptic Gregorian date and time (Howard
/// Hinnant's civil_from_days).
fn civil(t: i64) -> String {
    let days = t.div_euclid(86_400);
    let secs = t.rem_euclid(86_400);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02} {:02}:{:02}:{:02}", secs / 3600, secs % 3600 / 60, secs % 60)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parameters_are_checked_like_the_control_plane() {
        assert_eq!(Range::parse("15m"), Ok(Range::M15));
        assert_eq!(Range::parse("30d").map(Range::as_str), Ok("30d"));
        for bad in ["", "2h", "1H", "1h "] {
            assert!(Range::parse(bad).is_err(), "{bad:?}");
        }
        assert_eq!(metric_names("cpu.percent,net.eth0.rx_bps").ok(), Some(vec!["cpu.percent".to_string(), "net.eth0.rx_bps".into()]));
        assert!(metric_names(&"a".repeat(64)).is_ok());
        let sixteen = ["m"; 16].join(",");
        let long = "a".repeat(65);
        assert!(metric_names(&sixteen).is_ok());
        assert!(metric_names(&format!("{sixteen},m")).is_err());
        for bad in ["", "a,,b", "a,", "CPU", "cpu percent", "a/b", long.as_str()] {
            assert!(metric_names(bad).is_err(), "{bad:?}");
        }
        assert_eq!(kind("maintenance."), Ok("maintenance.".to_string()));
        for bad in ["", "maint-x", "a1", "A", long.as_str()] {
            assert!(kind(bad).is_err(), "{bad:?}");
        }
        assert_eq!(limit("1"), Ok(1));
        assert_eq!(limit("1000"), Ok(1000));
        for bad in ["0", "1001", "-1", "x", ""] {
            assert!(limit(bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn values_in_their_units() {
        assert_eq!(value("mem.available_bytes", 512.0, "B"), "512 B");
        assert_eq!(value("mem.available_bytes", 1536.0, "B"), "1.5 KiB");
        assert_eq!(value("mem.available_bytes", 3.0 * 1024.0 * 1024.0 * 1024.0, "B"), "3.0 GiB");
        assert_eq!(value("service.stephania.memory_bytes", 52_428_800.0, "B"), "50.0 MiB");
        assert_eq!(value("net.eth0.rx_bps", 2048.0, "B/s"), "2.0 KiB/s");
        assert_eq!(value("net.eth0.tx_bps", 0.0, "B/s"), "0 B/s");
        assert_eq!(value("cpu.percent", 12.345, "%"), "12.3 %");
        assert_eq!(value("cpu.temperature_c", 48.26, "°C"), "48.3 °C");
        assert_eq!(value("cpu.freq_mhz", 1500.0, "MHz"), "1500 MHz");
        assert_eq!(value("wifi.signal_dbm", -61.0, "dBm"), "-61 dBm");
        assert_eq!(value("load.1m", 0.5, ""), "0.50");
        assert_eq!(value("load.1m", 2.0, ""), "2");
        assert_eq!(value("x", 3.0, "rpm\u{1b}[2J"), "3 rpm?[2J");
    }

    #[test]
    fn throttling_flags_in_words() {
        assert_eq!(value(THROTTLED, 0.0, "bits"), "none");
        assert_eq!(throttled(0x5), "under-voltage, throttled");
        assert_eq!(throttled(0x5_0005), "under-voltage, throttled, under-voltage since boot, throttled since boot");
        assert_eq!(throttled(0x10_0002), "frequency capped, 0x100000");
        assert_eq!(value(THROTTLED, 0.5, "bits"), "0.50", "an average of flags is not decoded");
    }

    #[test]
    fn sparkline_scales_and_fits() {
        assert_eq!(sparkline(&[], 60), "");
        assert_eq!(sparkline(&[0.0, 7.0], 60), "▁█");
        assert_eq!(sparkline(&[0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0], 60), "▁▂▃▄▅▆▇█");
        assert_eq!(sparkline(&[5.0, 5.0, 5.0], 60), "▄▄▄");
        let long: Vec<f64> = (0..720u32).map(f64::from).collect();
        let line = sparkline(&long, SPARK_WIDTH);
        assert_eq!(line.chars().count(), SPARK_WIDTH);
        assert!(line.starts_with('▁') && line.ends_with('█'));
        assert_eq!(sparkline(&long[..61], SPARK_WIDTH).chars().count(), SPARK_WIDTH);
    }

    #[test]
    fn summaries() {
        assert_eq!(summarize(&[]), None);
        let s = summarize(&[(1.0, 2.0), (3.0, 9.0), (2.0, 4.0)]);
        assert_eq!(s, Some(Summary { min: 1.0, avg: 2.0, max: 3.0, peak: 9.0, last: 2.0 }));
    }

    #[test]
    fn tables_are_aligned() {
        let rows = vec![vec!["a".to_string(), "°C".into(), "x".into()], vec!["long-name".into(), "1".into(), String::new()]];
        assert_eq!(table(&rows), "a          °C  x\nlong-name  1\n");
    }

    #[test]
    fn current_values_sorted_by_name() {
        let body = json!({"at": null, "metrics": {
            "mem.used_percent": {"value": 41.27, "unit": "%", "description": "Memory in use"},
            "cpu.throttled": {"value": 0, "unit": "bits", "description": "Flags"},
            "load.1m": {"value": 0.25, "unit": "", "description": null}
        }});
        assert_eq!(current(&body), "METRIC            VALUE   DESCRIPTION\ncpu.throttled     none    Flags\nload.1m           0.25\nmem.used_percent  41.3 %  Memory in use\n");
        assert!(current(&json!({"at": null, "metrics": {}})).starts_with("No metrics yet"));
    }

    #[test]
    fn history_summary() {
        let series = json!({"step": 5, "from": 0, "to": 900, "available": ["cpu.percent", "mem.used_percent"],
            "series": {"cpu.percent": [[0, 10.0, 20.0], [5, 30.0, 50.0]], "mem.used_percent": []}});
        let current = json!({"metrics": {"cpu.percent": {"value": 1, "unit": "%", "description": ""}}});
        let names = ["cpu.percent".to_string(), "mem.used_percent".to_string()];
        let text = summary(&series, &current, &names, "15m").ok().unwrap_or_default();
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines[0], "Last 15m, 5 s per point");
        assert!(lines[1].starts_with("METRIC") && lines[1].ends_with("TREND"));
        assert_eq!(lines[2].split_whitespace().collect::<Vec<_>>(),
            ["cpu.percent", "10.0", "%", "20.0", "%", "30.0", "%", "50.0", "%", "30.0", "%", "▁█"]);
        assert_eq!(lines[3], "mem.used_percent  no data in this range");
        let missing = summary(&series, &current, &["disk.x".to_string()], "1h");
        assert_eq!(missing, Err("no data for disk.x (metrics with data: cpu.percent, mem.used_percent)".to_string()));
    }

    #[test]
    fn activity_entries() {
        let body = json!({"entries": [
            {"id": 2, "ts": 0, "kind": "maintenance.window_opened", "data": {"actor": "owner", "root": false, "expires_at": 300}},
            {"id": 1, "ts": 0, "kind": "scene.updated", "data": {"id": "a b", "tags": ["x"], "note": ""}}
        ]});
        let text = activity(&body);
        let lines: Vec<&str> = text.lines().collect();
        assert!(lines[0].ends_with("  maintenance.window_opened  actor=owner expires_at=300 root=false"), "{text}");
        assert!(lines[1].ends_with("  scene.updated              id=\"a b\" note=\"\" tags=[\"x\"]"), "{text}");
        assert_eq!(activity(&json!({"entries": []})), "No activity.\n");
        assert_eq!(compact(&json!({"k": "a\u{1b}b"})), "k=\"a\\u001bb\"");
    }

    #[test]
    fn civil_dates() {
        assert_eq!(civil(0), "1970-01-01 00:00:00");
        assert_eq!(civil(951_782_400), "2000-02-29 00:00:00");
        assert_eq!(civil(1_764_720_000), "2025-12-03 00:00:00");
        assert_eq!(civil(-86_400), "1969-12-31 00:00:00");
        assert_eq!(civil(4_102_444_799), "2099-12-31 23:59:59");
        assert_eq!(utc_time(1_764_720_000), "2025-12-03 00:00:00Z");
    }
}
