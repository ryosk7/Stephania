//! Test player and recorder nodes for ci/audio-graph.sh (not installed on
//! the device). Same bridge and real-time setup as stephania-audio.
//!
//!   stephania-audio-probe play   --name NODE [--rt-priority N] FILE.wav=PORT[,PORT]...
//!   stephania-audio-probe record --name NODE [--rt-priority N] --out FILE.wav [--max-seconds S] PORT...
//!
//! `play` loops each 48 kHz s16 file, one port per file channel. `record`
//! writes every port to one multichannel WAV on SIGINT/SIGTERM.
use std::sync::atomic::AtomicBool;
use std::{env, fs, io, process, thread};
use stephania_audio::{probe::{read_wav, Player, Recorder}, pw, routing::valid_name, stats::Stats};

fn run() -> io::Result<()> {
    let mut argv = env::args().skip(1);
    let mode = argv.next().unwrap_or_default();
    let (mut name, mut rt, mut out, mut max_seconds, mut rest) = (String::new(), 0i32, None, 120usize, Vec::new());
    while let Some(a) = argv.next() {
        let mut value = || argv.next().ok_or_else(|| io::Error::other(format!("{a} needs a value")));
        match a.as_str() {
            "--name" => name = value()?,
            "--rt-priority" => rt = value()?.parse().map_err(io::Error::other)?,
            "--out" => out = Some(value()?),
            "--max-seconds" => max_seconds = value()?.parse().map_err(io::Error::other)?,
            _ => rest.push(a),
        }
    }
    if name.is_empty() { return Err(io::Error::other("--name required")); }
    let stats = Stats::new();
    let done = AtomicBool::new(false);
    let serve = |inputs: &[String], outputs: &[String], f: &pw::Process<'_>| {
        let node = pw::Node { name: &name, quantum: 128, rt_priority: rt, inputs, outputs };
        thread::scope(|s| {
            s.spawn(|| pw::report_every_second(&stats, &done));
            let r = pw::run(&node, &stats, f);
            done.store(true, std::sync::atomic::Ordering::Relaxed);
            r
        })
    };
    match mode.as_str() {
        "play" => {
            let (mut ports, mut channels) = (Vec::new(), Vec::new());
            for spec in &rest {
                let (file, names) = spec.split_once('=').ok_or_else(|| io::Error::other(format!("{spec}: expected FILE=PORT[,PORT]")))?;
                let chans = read_wav(&fs::read(file)?)?;
                let names: Vec<&str> = names.split(',').collect();
                if names.len() != chans.len() { return Err(io::Error::other(format!("{file}: {} channels, {} ports", chans.len(), names.len()))); }
                ports.extend(names.iter().map(|s| s.to_string()));
                channels.extend(chans);
            }
            if ports.iter().any(|p| !valid_name(p)) { return Err(io::Error::other("invalid port name")); }
            let len = channels.iter().map(Vec::len).min().unwrap_or(0);
            for c in &mut channels { c.truncate(len); }
            let player = Player::new(channels)?;
            serve(&[], &ports, &|_, outs| player.play(outs))
        }
        "record" => {
            let out = out.ok_or_else(|| io::Error::other("--out required"))?;
            if rest.is_empty() || rest.iter().any(|p| !valid_name(p)) { return Err(io::Error::other("record needs valid port names")); }
            let recorder = Recorder::new(rest.len(), max_seconds * 48000);
            let r = serve(&rest, &[], &|ins, _| recorder.record(ins));
            recorder.save(&out)?;
            eprintln!("stephania-audio-probe: recorded {} frames to {out}", recorder.frames());
            r
        }
        _ => Err(io::Error::other("usage: stephania-audio-probe play|record ...")),
    }?;
    println!("{}", stats.snapshot().to_json());
    Ok(())
}

fn main() {
    pw::block_stop_signals();
    if let Err(e) = run() {
        eprintln!("stephania-audio-probe: {e}");
        process::exit(1);
    }
}
