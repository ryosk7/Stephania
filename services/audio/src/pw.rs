//! Safe wrapper around src/pw_bridge.c: run one PipeWire filter node until
//! SIGINT/SIGTERM, calling `process` on the real-time data thread once per
//! graph cycle with every port's buffer.
use crate::routing::MAX_PORTS;
use crate::stats::{Cycle, Stats};
use std::ffi::{c_char, c_int, c_void, CString};
use std::{io, process};

type ProcessFn = extern "C" fn(*mut c_void, *const *const f32, *const *mut f32, u32, u64, u64);

extern "C" {
    fn steph_pw_run(node_name: *const c_char, quantum: u32, n_in: u32, in_names: *const *const c_char,
                    n_out: u32, out_names: *const *const c_char, process: ProcessFn, user: *mut c_void) -> c_int;
}

pub type Process<'a> = dyn Fn(&[&[f32]], &mut [&mut [f32]]) + Sync + 'a;

pub struct Node<'a> {
    pub name: &'a str,
    pub quantum: u32,
    /// SCHED_FIFO priority the data thread takes when PipeWire's module-rt
    /// granted none (no RTKit on a headless box); 0 = leave as is.
    pub rt_priority: i32,
    pub inputs: &'a [String],
    pub outputs: &'a [String],
}

struct Ctx<'a> {
    process: &'a Process<'a>,
    stats: &'a Stats,
    rt_priority: i32,
    n_in: usize,
    n_out: usize,
}

pub fn monotonic_ns() -> u64 {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: valid out-pointer. CLOCK_MONOTONIC is the clock of PipeWire's `clock.nsec`.
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut ts) };
    ts.tv_sec as u64 * 1_000_000_000 + ts.tv_nsec as u64
}

fn ensure_realtime(ctx: &Ctx<'_>) {
    // SAFETY: plain syscalls on the calling (data) thread.
    unsafe {
        let mut policy = libc::sched_getscheduler(0);
        if policy != libc::SCHED_FIFO && policy != libc::SCHED_RR && ctx.rt_priority > 0 {
            let param = libc::sched_param { sched_priority: ctx.rt_priority };
            if libc::pthread_setschedparam(libc::pthread_self(), libc::SCHED_FIFO, &param) == 0 {
                policy = libc::SCHED_FIFO;
            }
        }
        ctx.stats.set_policy(i64::from(policy));
    }
}

extern "C" fn trampoline(user: *mut c_void, ins: *const *const f32, outs: *const *mut f32, frames: u32, position: u64, nsec: u64) {
    let result = std::panic::catch_unwind(|| {
        let start_ns = monotonic_ns();
        // SAFETY: `user` is the Ctx on run()'s stack for the whole node lifetime.
        let ctx = unsafe { &*(user as *const Ctx<'_>) };
        if !ctx.stats.policy_known() { ensure_realtime(ctx); }
        let n = frames as usize;
        let mut inputs: [&[f32]; MAX_PORTS] = [&[]; MAX_PORTS];
        let mut outputs: [&mut [f32]; MAX_PORTS] = std::array::from_fn(|_| <&mut [f32]>::default());
        // SAFETY: the bridge passes n_in/n_out valid, distinct buffers of `frames` floats.
        unsafe {
            for (i, slot) in inputs.iter_mut().enumerate().take(ctx.n_in) { *slot = std::slice::from_raw_parts(*ins.add(i), n); }
            for (o, slot) in outputs.iter_mut().enumerate().take(ctx.n_out) { *slot = std::slice::from_raw_parts_mut(*outs.add(o), n); }
        }
        (ctx.process)(&inputs[..ctx.n_in], &mut outputs[..ctx.n_out]);
        ctx.stats.record(Cycle { position, frames, wakeup_ns: nsec, start_ns, end_ns: monotonic_ns() });
    });
    // Never unwind into C; a restart (systemd) is the recovery.
    if result.is_err() { process::abort(); }
}

/// Call first in `main`, before any thread exists: PipeWire receives
/// SIGINT/SIGTERM through a signalfd, which only works when no thread
/// leaves them unblocked (otherwise the default action kills the process
/// without a clean stop).
pub fn block_stop_signals() {
    // SAFETY: initialises a local sigset and changes this thread's mask,
    // which threads spawned later inherit.
    unsafe {
        let mut set: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut set);
        libc::sigaddset(&mut set, libc::SIGINT);
        libc::sigaddset(&mut set, libc::SIGTERM);
        libc::pthread_sigmask(libc::SIG_BLOCK, &set, std::ptr::null_mut());
    }
}

/// Blocks until the node is stopped by SIGINT/SIGTERM or fails.
pub fn run(node: &Node<'_>, stats: &Stats, process: &Process<'_>) -> io::Result<()> {
    if node.inputs.len() > MAX_PORTS || node.outputs.len() > MAX_PORTS {
        return Err(io::Error::other(format!("at most {MAX_PORTS} ports per direction")));
    }
    let c = |s: &str| CString::new(s).map_err(io::Error::other);
    let name = c(node.name)?;
    let ins = node.inputs.iter().map(|s| c(s)).collect::<io::Result<Vec<_>>>()?;
    let outs = node.outputs.iter().map(|s| c(s)).collect::<io::Result<Vec<_>>>()?;
    let in_ptrs: Vec<*const c_char> = ins.iter().map(|s| s.as_ptr()).collect();
    let out_ptrs: Vec<*const c_char> = outs.iter().map(|s| s.as_ptr()).collect();
    let ctx = Ctx { process, stats, rt_priority: node.rt_priority, n_in: ins.len(), n_out: outs.len() };
    // SAFETY: every pointer outlives the call, which returns only after the
    // data thread has stopped.
    let rc = unsafe {
        steph_pw_run(name.as_ptr(), node.quantum, in_ptrs.len() as u32, in_ptrs.as_ptr(), out_ptrs.len() as u32,
                     out_ptrs.as_ptr(), trampoline, &ctx as *const Ctx<'_> as *mut c_void)
    };
    if rc < 0 { return Err(io::Error::from_raw_os_error(-rc)); }
    Ok(())
}

/// Prints `stats` as one JSON line per second until `done`, then once more.
pub fn report_every_second(stats: &Stats, done: &std::sync::atomic::AtomicBool) {
    use std::sync::atomic::Ordering;
    while !done.load(Ordering::Relaxed) {
        std::thread::sleep(std::time::Duration::from_secs(1));
        println!("{}", stats.take_interval().to_json());
    }
}
