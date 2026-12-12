//! HashVPN core library.
//!
//! Shared business logic for all platforms:
//! - node data model and embedded node catalog
//! - VLESS share-link (URI) parsing
//! - sing-box JSON configuration generation
//! - connection state / statistics types
//!
//! Platform-specific VPN tunnel handling (TUN, VpnService,
//! Network Extension, system proxy) lives in the `native/` layer
//! and is NOT part of this crate.

pub mod engine;
pub mod error;
pub mod nodes;
pub mod singbox;
pub mod state;
pub mod stats;
pub mod vless_uri;

pub use engine::manager::{SessionStats, SingBoxManager};
pub use engine::binary::SingBox;
pub use singbox::{ConfigOverrides, ProxyMode};

pub use error::{CoreError, Result};
pub use nodes::{NodeCatalog, NodeConfig};
pub use state::ConnectionState;
pub use stats::{SpeedSample, TrafficStats};
