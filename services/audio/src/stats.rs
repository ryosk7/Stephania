//! Real-time health of the node, written by the data thread with relaxed
//! atomics and read by the reporter thread.
//!
//! - *Missed cycle*: a jump in the graph clock position. PipeWire advanced
//!   the clock without running this node for those samples.
//! - *Late cycle*: the cycle finished more than one period after the driver
//!   woke up (`clock.nsec`, CLOCK_MONOTONIC). With a sound card as driver
//!   that is an underrun at the PA; with a timer driver it is the same
//!   scheduling failure, which is why CI can measure it.
use std::sync::atomic::{AtomicI64, AtomicU64, Ordering::Relaxed};

pub const RATE: u64 = 48_000;

#[derive(Default)]
pub struct Stats {
    cycles: AtomicU64,
    missed_cycles: AtomicU64,
    missed_frames: AtomicU64,
    late_cycles: AtomicU64,
    max_process_ns: AtomicU64,
    /// Driver wake-up to the end of this node's processing.
    max_cycle_ns: AtomicU64,
    /// Since the last `take_interval` (the reporter's one-second window).
    interval_process_ns: AtomicU64,
    interval_cycle_ns: AtomicU64,
    /// Driver wake-up to the start of this node (scheduling of the chain).
    interval_start_delay_ns: AtomicU64,
    quantum: AtomicU64,
    /// Expected clock position of the next cycle (`u64::MAX` = none yet).
    next_position: AtomicU64,
    /// Scheduling policy of the data thread (-1 = not yet known).
    policy: AtomicI64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Snapshot {
    pub cycles: u64,
    pub missed_cycles: u64,
    pub missed_frames: u64,
    pub late_cycles: u64,
    pub max_process_us: u64,
    pub max_cycle_us: u64,
    pub quantum: u64,
    pub realtime: bool,
    /// Maxima since the previous interval snapshot (0 in a cumulative one).
    pub interval_process_us: u64,
    pub interval_cycle_us: u64,
    pub interval_start_delay_us: u64,
}

/// One graph cycle as seen by the node.
#[derive(Debug, Clone, Copy)]
pub struct Cycle {
    pub position: u64,
    pub frames: u32,
    /// Driver wake-up (CLOCK_MONOTONIC ns); 0 when the driver gives none.
    pub wakeup_ns: u64,
    pub start_ns: u64,
    pub end_ns: u64,
}

impl Stats {
    pub fn new() -> Self {
        let s = Self::default();
        s.next_position.store(u64::MAX, Relaxed);
        s.policy.store(-1, Relaxed);
        s
    }

    pub fn record(&self, c: Cycle) {
        let expected = self.next_position.swap(c.position + u64::from(c.frames), Relaxed);
        if expected != u64::MAX && c.position > expected {
            self.missed_cycles.fetch_add(1, Relaxed);
            self.missed_frames.fetch_add(c.position - expected, Relaxed);
        }
        self.cycles.fetch_add(1, Relaxed);
        self.quantum.store(u64::from(c.frames), Relaxed);
        let process = c.end_ns.saturating_sub(c.start_ns);
        self.max_process_ns.fetch_max(process, Relaxed);
        self.interval_process_ns.fetch_max(process, Relaxed);
        if c.wakeup_ns != 0 && c.wakeup_ns <= c.start_ns {
            let cycle = c.end_ns - c.wakeup_ns;
            self.max_cycle_ns.fetch_max(cycle, Relaxed);
            self.interval_cycle_ns.fetch_max(cycle, Relaxed);
            self.interval_start_delay_ns.fetch_max(c.start_ns - c.wakeup_ns, Relaxed);
            if cycle > u64::from(c.frames) * 1_000_000_000 / RATE { self.late_cycles.fetch_add(1, Relaxed); }
        }
    }

    pub fn set_policy(&self, policy: i64) { self.policy.store(policy, Relaxed); }
    pub fn policy_known(&self) -> bool { self.policy.load(Relaxed) >= 0 }

    /// Snapshot that also resets the interval maxima.
    pub fn take_interval(&self) -> Snapshot {
        let mut s = self.snapshot();
        s.interval_process_us = self.interval_process_ns.swap(0, Relaxed) / 1000;
        s.interval_cycle_us = self.interval_cycle_ns.swap(0, Relaxed) / 1000;
        s.interval_start_delay_us = self.interval_start_delay_ns.swap(0, Relaxed) / 1000;
        s
    }

    pub fn snapshot(&self) -> Snapshot {
        let policy = self.policy.load(Relaxed);
        Snapshot {
            cycles: self.cycles.load(Relaxed),
            missed_cycles: self.missed_cycles.load(Relaxed),
            missed_frames: self.missed_frames.load(Relaxed),
            late_cycles: self.late_cycles.load(Relaxed),
            max_process_us: self.max_process_ns.load(Relaxed) / 1000,
            max_cycle_us: self.max_cycle_ns.load(Relaxed) / 1000,
            quantum: self.quantum.load(Relaxed),
            realtime: policy == i64::from(libc::SCHED_FIFO) || policy == i64::from(libc::SCHED_RR),
            interval_process_us: 0,
            interval_cycle_us: 0,
            interval_start_delay_us: 0,
        }
    }
}

impl Snapshot {
    pub fn to_json(&self) -> String {
        format!(
            concat!("{{\"cycles\":{},\"missed_cycles\":{},\"missed_frames\":{},\"late_cycles\":{},\"max_process_us\":{},",
                    "\"max_cycle_us\":{},\"quantum\":{},\"realtime\":{},\"interval_process_us\":{},\"interval_cycle_us\":{},",
                    "\"interval_start_delay_us\":{}}}"),
            self.cycles, self.missed_cycles, self.missed_frames, self.late_cycles, self.max_process_us,
            self.max_cycle_us, self.quantum, self.realtime, self.interval_process_us, self.interval_cycle_us,
            self.interval_start_delay_us
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cycle(position: u64, wakeup_ns: u64, start_ns: u64, end_ns: u64) -> Cycle {
        Cycle { position, frames: 128, wakeup_ns, start_ns, end_ns }
    }

    #[test]
    fn counts_clock_jumps_and_late_cycles() {
        let s = Stats::new();
        s.record(cycle(1000, 1_000_000, 1_100_000, 1_105_000));
        s.record(cycle(1128, 3_000_000, 3_050_000, 3_059_000));
        // Two cycles skipped, and finished 3 ms after wake-up (period 2.67 ms).
        s.record(cycle(1256 + 256, 9_000_000, 11_990_000, 12_000_000));
        let snap = s.snapshot();
        assert_eq!((snap.cycles, snap.missed_cycles, snap.missed_frames, snap.late_cycles), (3, 1, 256, 1));
        assert_eq!((snap.max_process_us, snap.max_cycle_us, snap.quantum), (10, 3000, 128));
        assert!(!snap.realtime);
        s.set_policy(i64::from(libc::SCHED_FIFO));
        assert!(s.snapshot().realtime);
        let i = s.take_interval();
        assert_eq!((i.interval_process_us, i.interval_cycle_us, i.interval_start_delay_us), (10, 3000, 2990));
        let i = s.take_interval();
        assert_eq!((i.interval_cycle_us, i.max_cycle_us), (0, 3000), "interval resets, cumulative stays");
    }

    #[test]
    fn missing_wakeup_time_is_not_counted_late() {
        let s = Stats::new();
        s.record(cycle(0, 0, 5_000_000, 5_001_000));
        assert_eq!((s.snapshot().late_cycles, s.snapshot().max_cycle_us), (0, 0));
    }
}
