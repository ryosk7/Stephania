//! Venue audio engine (docs/AUDIO.md "Venue audio"). PipeWire owns the
//! devices, clocks and scheduling; this crate owns what the sound becomes:
//! routing from named inputs to named outputs (PA, monitors, Program), and
//! later per-input processing and feedback suppression.
//!
//! Everything that runs on PipeWire's real-time data thread is here and is
//! allocation-free and lock-free: `Router::mix` and `Stats::record`.
pub mod probe;
pub mod routing;
pub mod stats;
#[cfg(feature = "pipewire")]
pub mod pw;
