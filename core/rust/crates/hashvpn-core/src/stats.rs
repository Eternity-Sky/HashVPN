use serde::{Deserialize, Serialize};

/// Instantaneous throughput sample (bytes per second).
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize)]
pub struct SpeedSample {
    pub down_bps: u64,
    pub up_bps: u64,
    /// Unix epoch milliseconds of the sample.
    pub at_unix_ms: i64,
}

/// Cumulative traffic counters.
/// `session_*` resets on each connect; `total_*` persists across
/// sessions (persisted by the platform layer if desired).
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize)]
pub struct TrafficStats {
    pub session_down: u64,
    pub session_up: u64,
    pub total_down: u64,
    pub total_up: u64,
}

impl TrafficStats {
    /// Fold a raw byte-delta sample into cumulative counters.
    pub fn add(&mut self, down_delta: u64, up_delta: u64) {
        self.session_down += down_delta;
        self.session_up += up_delta;
        self.total_down += down_delta;
        self.total_up += up_delta;
    }

    /// Begin a new session: session counters reset, totals persist.
    pub fn reset_session(&mut self) {
        self.session_down = 0;
        self.session_up = 0;
    }
}
