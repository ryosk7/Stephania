//! stephania-audio: the venue audio node (docs/AUDIO.md "Venue audio").
//!
//! Registers one PipeWire filter node with the configured input and output
//! ports and mixes every graph cycle on PipeWire's real-time thread. Links
//! to devices and to the media engine are made explicitly (WirePlumber's
//! linking policy is off), so nothing reaches the PA unless it was routed.
//!
//! Usage:
//!   stephania-audio [--name stephania.audio] [--quantum 128] [--rt-priority N]
//!                   --input NAME... --output NAME... [--route IN=OUT[:GAIN_DB]]...
//! Health is printed as one JSON line per second on stdout, and once more
//! on exit (SIGINT/SIGTERM).
use std::sync::atomic::{AtomicBool, Ordering};
use std::{env, io, process, thread};
use stephania_audio::{pw, routing::Router, stats::Stats};

struct Args {
    name: String,
    quantum: u32,
    rt_priority: i32,
    inputs: Vec<String>,
    outputs: Vec<String>,
    routes: Vec<String>,
}

fn parse(mut argv: impl Iterator<Item = String>) -> Result<Args, String> {
    let mut a = Args { name: "stephania.audio".into(), quantum: 128, rt_priority: 0, inputs: vec![], outputs: vec![], routes: vec![] };
    while let Some(flag) = argv.next() {
        let mut value = || argv.next().ok_or(format!("{flag} needs a value"));
        match flag.as_str() {
            "--name" => a.name = value()?,
            "--quantum" => a.quantum = value()?.parse().ok().filter(|q: &u32| (32..=8192).contains(q) && q.is_power_of_two())
                .ok_or("--quantum must be a power of two within 32..8192")?,
            "--rt-priority" => a.rt_priority = value()?.parse().ok().filter(|p: &i32| (0..=99).contains(p)).ok_or("--rt-priority must be 0..99")?,
            "--input" => a.inputs.push(value()?),
            "--output" => a.outputs.push(value()?),
            "--route" => a.routes.push(value()?),
            _ => return Err(format!("unknown argument {flag}")),
        }
    }
    if !valid_node_name(&a.name) { return Err("--name must be a plain node name".into()); }
    Ok(a)
}

pub fn valid_node_name(name: &str) -> bool {
    (1..=64).contains(&name.len()) && name.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

fn run() -> io::Result<()> {
    let args = parse(env::args().skip(1)).map_err(io::Error::other)?;
    let router = Router::new(&args.inputs, &args.outputs, &args.routes).map_err(io::Error::other)?;
    let stats = Stats::new();
    let done = AtomicBool::new(false);
    eprintln!("stephania-audio: node {} quantum {} inputs {:?} outputs {:?} routes {}",
              args.name, args.quantum, router.inputs, router.outputs, router.routes().len());
    let node = pw::Node { name: &args.name, quantum: args.quantum, rt_priority: args.rt_priority,
                          inputs: &router.inputs, outputs: &router.outputs };
    let result = thread::scope(|s| {
        s.spawn(|| pw::report_every_second(&stats, &done));
        let r = pw::run(&node, &stats, &|ins, outs| router.mix(ins, outs));
        done.store(true, Ordering::Relaxed);
        r
    });
    println!("{}", stats.snapshot().to_json());
    result
}

fn main() {
    pw::block_stop_signals();
    if let Err(e) = run() {
        eprintln!("stephania-audio: {e}");
        process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::parse;

    fn p(v: &[&str]) -> Result<super::Args, String> { parse(v.iter().map(|s| s.to_string())) }

    #[test]
    fn parses_flags() {
        let a = p(&["--input", "mic", "--output", "pa", "--route", "mic=pa:-3", "--quantum", "256", "--rt-priority", "80"]).unwrap();
        assert_eq!((a.inputs, a.outputs, a.routes, a.quantum, a.rt_priority),
                   (vec!["mic".to_string()], vec!["pa".to_string()], vec!["mic=pa:-3".to_string()], 256, 80));
        for bad in [&["--quantum", "100"][..], &["--quantum"], &["--rt-priority", "120"], &["--name", "a b"], &["--bogus"]] {
            assert!(p(bad).is_err(), "{bad:?}");
        }
    }
}
