//! Test signal player and recorder for ci/audio-graph.sh. Both are plain
//! filter nodes with fixed DSP ports, so they work in a graph without a
//! session manager (PipeWire streams wait for one to configure their
//! ports). Real-time side: copy into or out of preallocated memory only.
use std::fs;
use std::io;
use std::sync::atomic::{AtomicUsize, Ordering};

/// 16-bit PCM WAV, any channel count, 48 kHz. Returns one Vec per channel.
pub fn read_wav(bytes: &[u8]) -> io::Result<Vec<Vec<f32>>> {
    let bad = |m: &str| io::Error::new(io::ErrorKind::InvalidData, m.to_string());
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" { return Err(bad("not a WAV file")); }
    let (mut pos, mut channels, mut data) = (12usize, 0usize, None);
    while pos + 8 <= bytes.len() {
        let id = &bytes[pos..pos + 4];
        let len = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let body = bytes.get(pos + 8..pos + 8 + len).ok_or_else(|| bad("truncated chunk"))?;
        if id == b"fmt " {
            if len < 16 { return Err(bad("short fmt chunk")); }
            let format = u16::from_le_bytes([body[0], body[1]]);
            channels = usize::from(u16::from_le_bytes([body[2], body[3]]));
            let rate = u32::from_le_bytes(body[4..8].try_into().unwrap());
            let bits = u16::from_le_bytes([body[14], body[15]]);
            if format != 1 || bits != 16 || rate != 48000 || channels == 0 { return Err(bad("need 16-bit PCM at 48 kHz")); }
        } else if id == b"data" {
            data = Some(body);
        }
        pos += 8 + len + (len & 1);
    }
    let data = data.ok_or_else(|| bad("no data chunk"))?;
    if channels == 0 { return Err(bad("no fmt chunk")); }
    let mut out = vec![Vec::with_capacity(data.len() / 2 / channels); channels];
    for (k, s) in data.as_chunks::<2>().0.iter().enumerate() {
        out[k % channels].push(f32::from(i16::from_le_bytes(*s)) / 32768.0);
    }
    Ok(out)
}

pub fn wav_bytes(channels: &[&[f32]]) -> Vec<u8> {
    let frames = channels.iter().map(|c| c.len()).min().unwrap_or(0);
    let n = channels.len() as u16;
    let data_len = (frames * channels.len() * 2) as u32;
    let mut b = Vec::with_capacity(44 + data_len as usize);
    b.extend_from_slice(b"RIFF");
    b.extend_from_slice(&(36 + data_len).to_le_bytes());
    b.extend_from_slice(b"WAVEfmt ");
    b.extend_from_slice(&16u32.to_le_bytes());
    b.extend_from_slice(&1u16.to_le_bytes());
    b.extend_from_slice(&n.to_le_bytes());
    b.extend_from_slice(&48000u32.to_le_bytes());
    b.extend_from_slice(&(48000 * u32::from(n) * 2).to_le_bytes());
    b.extend_from_slice(&(n * 2).to_le_bytes());
    b.extend_from_slice(&16u16.to_le_bytes());
    b.extend_from_slice(b"data");
    b.extend_from_slice(&data_len.to_le_bytes());
    for i in 0..frames {
        for c in channels {
            let v = (c[i] * 32768.0).round().clamp(-32768.0, 32767.0) as i16;
            b.extend_from_slice(&v.to_le_bytes());
        }
    }
    b
}

/// Plays channels in a loop, one per output port.
pub struct Player {
    channels: Vec<Vec<f32>>,
    position: AtomicUsize,
}

impl Player {
    pub fn new(channels: Vec<Vec<f32>>) -> io::Result<Self> {
        if channels.is_empty() || channels.iter().any(|c| c.is_empty() || c.len() != channels[0].len()) {
            return Err(io::Error::other("player needs equal, non-empty channels"));
        }
        Ok(Self { channels, position: AtomicUsize::new(0) })
    }

    pub fn ports(&self) -> usize { self.channels.len() }

    pub fn play(&self, outputs: &mut [&mut [f32]]) {
        let len = self.channels[0].len();
        let start = self.position.load(Ordering::Relaxed);
        let frames = outputs.first().map_or(0, |o| o.len());
        for (out, ch) in outputs.iter_mut().zip(&self.channels) {
            for (k, d) in out.iter_mut().enumerate() { *d = ch[(start + k) % len]; }
        }
        self.position.store((start + frames) % len, Ordering::Relaxed);
    }
}

/// Records every input port into preallocated memory (stops when full).
pub struct Recorder {
    channels: Vec<std::cell::UnsafeCell<Vec<f32>>>,
    written: AtomicUsize,
}

// SAFETY: only the data thread writes (`record`), and `take` runs after the
// node stopped; `written` publishes the length.
unsafe impl Sync for Recorder {}

impl Recorder {
    pub fn new(ports: usize, max_frames: usize) -> Self {
        Self { channels: (0..ports).map(|_| std::cell::UnsafeCell::new(vec![0.0; max_frames])).collect(), written: AtomicUsize::new(0) }
    }

    pub fn record(&self, inputs: &[&[f32]]) {
        let at = self.written.load(Ordering::Relaxed);
        let frames = inputs.first().map_or(0, |i| i.len());
        let mut n = frames;
        for (cell, input) in self.channels.iter().zip(inputs) {
            // SAFETY: single writer (see `unsafe impl Sync`).
            let buf = unsafe { &mut *cell.get() };
            n = n.min(buf.len().saturating_sub(at));
            buf[at..at + n].copy_from_slice(&input[..n]);
        }
        self.written.store(at + n, Ordering::Release);
    }

    pub fn frames(&self) -> usize { self.written.load(Ordering::Acquire) }

    /// After the node has stopped.
    pub fn save(&self, path: &str) -> io::Result<()> {
        let n = self.frames();
        // SAFETY: the data thread is gone (steph_pw_run returned).
        let chans: Vec<&[f32]> = self.channels.iter().map(|c| unsafe { &(&*c.get())[..n] }).collect();
        fs::write(path, wav_bytes(&chans))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wav_roundtrip_is_exact_for_s16_values() {
        let a: Vec<f32> = (0..100).map(|i| (i * 300 - 15000) as f32 / 32768.0).collect();
        let b: Vec<f32> = a.iter().map(|x| -x).collect();
        let back = read_wav(&wav_bytes(&[&a, &b])).unwrap();
        assert_eq!(back, vec![a, b]);
        assert!(read_wav(b"RIFF....WAVE").is_err());
    }

    #[test]
    fn player_loops_and_recorder_stops_when_full() {
        let p = Player::new(vec![vec![1.0, 2.0, 3.0]]).unwrap();
        let mut out = [0.0f32; 4];
        p.play(&mut [&mut out]);
        assert_eq!(out, [1.0, 2.0, 3.0, 1.0]);
        p.play(&mut [&mut out[..2]]);
        assert_eq!(&out[..2], &[2.0, 3.0]);
        let r = Recorder::new(1, 5);
        r.record(&[&[1.0, 2.0, 3.0]]);
        r.record(&[&[4.0, 5.0, 6.0]]);
        assert_eq!(r.frames(), 5);
    }
}
