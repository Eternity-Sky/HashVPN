use serde::{Deserialize, Serialize};

/// Connection lifecycle states surfaced to the UI.
/// These mirror what the platform tunnel layer reports; they are
/// never set optimistically by the UI itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConnectionState {
    Disconnected,
    Connecting,
    Connected,
    Disconnecting,
    Reconnecting,
    Error,
}

impl ConnectionState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Disconnected => "disconnected",
            Self::Connecting => "connecting",
            Self::Connected => "connected",
            Self::Disconnecting => "disconnecting",
            Self::Reconnecting => "reconnecting",
            Self::Error => "error",
        }
    }
}

/// Events emitted by the core toward Flutter / native observers.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ConnectionEvent {
    StateChanged { state: ConnectionState },
    /// Human-readable error detail; never contains secrets.
    Error { message: String },
    /// Node latency probe result in milliseconds.
    Latency { node_id: String, latency_ms: Option<u32> },
}
