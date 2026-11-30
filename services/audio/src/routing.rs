//! Routing matrix: every output is the sum of its routed inputs, each with
//! its own gain. Validation happens once, before the node starts; `mix`
//! then only reads precomputed indices and gains.
use std::fmt;

pub const MAX_PORTS: usize = 16;
pub const MIN_GAIN_DB: f32 = -60.0;
pub const MAX_GAIN_DB: f32 = 12.0;

#[derive(Debug, Clone, PartialEq)]
pub struct Route {
    pub input: usize,
    pub output: usize,
    pub gain: f32,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Router {
    pub inputs: Vec<String>,
    pub outputs: Vec<String>,
    routes: Vec<Route>,
}

#[derive(Debug, PartialEq)]
pub struct Error(pub String);

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.write_str(&self.0) }
}

impl std::error::Error for Error {}

fn err<T>(message: impl Into<String>) -> Result<T, Error> { Err(Error(message.into())) }

/// Port names become PipeWire port names: short, plain identifiers.
pub fn valid_name(name: &str) -> bool {
    (1..=32).contains(&name.len())
        && name.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
        && name.as_bytes()[0].is_ascii_lowercase()
}

pub fn db_to_gain(db: f32) -> f32 { 10f32.powf(db / 20.0) }

impl Router {
    /// `routes` are `input=output[:gain_db]` (gain defaults to 0 dB).
    pub fn new(inputs: &[String], outputs: &[String], routes: &[String]) -> Result<Self, Error> {
        if inputs.len() > MAX_PORTS || outputs.len() > MAX_PORTS {
            return err(format!("at most {MAX_PORTS} inputs and {MAX_PORTS} outputs"));
        }
        if outputs.is_empty() { return err("at least one output"); }
        let mut seen: Vec<&str> = Vec::new();
        for name in inputs.iter().chain(outputs) {
            if !valid_name(name) { return err(format!("invalid port name {name:?} (a-z, 0-9, _; starts with a letter)")); }
            if seen.contains(&name.as_str()) { return err(format!("duplicate port name {name}")); }
            seen.push(name);
        }
        let mut parsed: Vec<Route> = Vec::new();
        for spec in routes {
            let (input, rest) = spec.split_once('=').ok_or_else(|| Error(format!("route {spec:?}: expected input=output[:gain_db]")))?;
            let (output, gain_db) = match rest.split_once(':') {
                Some((o, g)) => (o, g.parse::<f32>().ok().filter(|g| g.is_finite())
                    .ok_or_else(|| Error(format!("route {spec:?}: gain must be a number")))?),
                None => (rest, 0.0),
            };
            if !(MIN_GAIN_DB..=MAX_GAIN_DB).contains(&gain_db) {
                return err(format!("route {spec:?}: gain must be within {MIN_GAIN_DB}..{MAX_GAIN_DB} dB"));
            }
            let i = inputs.iter().position(|n| n == input).ok_or_else(|| Error(format!("route {spec:?}: unknown input {input}")))?;
            let o = outputs.iter().position(|n| n == output).ok_or_else(|| Error(format!("route {spec:?}: unknown output {output}")))?;
            if parsed.iter().any(|r| r.input == i && r.output == o) { return err(format!("route {spec:?}: duplicate")); }
            parsed.push(Route { input: i, output: o, gain: db_to_gain(gain_db) });
        }
        Ok(Self { inputs: inputs.to_vec(), outputs: outputs.to_vec(), routes: parsed })
    }

    pub fn routes(&self) -> &[Route] { &self.routes }

    /// One graph cycle. `inputs[i]` and `outputs[o]` hold the same number of
    /// frames. Outputs without routes are silent. No allocation.
    pub fn mix(&self, inputs: &[&[f32]], outputs: &mut [&mut [f32]]) {
        for out in outputs.iter_mut() { out.fill(0.0); }
        for r in &self.routes {
            let (src, dst) = (inputs[r.input], &mut *outputs[r.output]);
            if r.gain == 1.0 {
                for (d, s) in dst.iter_mut().zip(src) { *d += *s; }
            } else {
                for (d, s) in dst.iter_mut().zip(src) { *d += *s * r.gain; }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn names(v: &[&str]) -> Vec<String> { v.iter().map(|s| s.to_string()).collect() }

    fn router(routes: &[&str]) -> Router {
        Router::new(&names(&["mic", "hdmi_l"]), &names(&["pa_l", "program_l"]), &names(routes)).unwrap()
    }

    #[test]
    fn mixes_routed_inputs_only() {
        let r = router(&["mic=pa_l", "mic=program_l", "hdmi_l=program_l:-6"]);
        let mic = [0.5f32, -0.25, 0.0];
        let hdmi = [0.2f32, 0.2, 0.2];
        let (mut pa, mut program) = ([9.0f32; 3], [9.0f32; 3]);
        r.mix(&[&mic, &hdmi], &mut [&mut pa, &mut program]);
        assert_eq!(pa, mic, "PA is bit-exact mic at unity and carries no HDMI");
        let g = db_to_gain(-6.0);
        for k in 0..3 { assert!((program[k] - (mic[k] + hdmi[k] * g)).abs() < 1e-7); }
    }

    #[test]
    fn unrouted_output_is_silent() {
        let r = router(&["mic=program_l"]);
        let (mut pa, mut program) = ([1.0f32; 4], [0.0f32; 4]);
        r.mix(&[&[0.3; 4], &[0.3; 4]], &mut [&mut pa, &mut program]);
        assert_eq!(pa, [0.0; 4]);
    }

    #[test]
    fn rejects_invalid_configurations() {
        let ins = names(&["mic"]);
        let outs = names(&["pa"]);
        for (i, o, r) in [
            (names(&["Mic"]), outs.clone(), vec![]),
            (names(&["mic", "mic"]), outs.clone(), vec![]),
            (ins.clone(), names(&["mic"]), vec![]),
            (ins.clone(), vec![], vec![]),
            (ins.clone(), outs.clone(), names(&["mic"])),
            (ins.clone(), outs.clone(), names(&["aux=pa"])),
            (ins.clone(), outs.clone(), names(&["mic=pa:20"])),
            (ins.clone(), outs.clone(), names(&["mic=pa:loud"])),
            (ins.clone(), outs.clone(), names(&["mic=pa", "mic=pa:-3"])),
        ] {
            assert!(Router::new(&i, &o, &r).is_err(), "{i:?} {o:?} {r:?}");
        }
    }
}
