//! sing-box process engine: binary discovery, config check, process
//! lifecycle, stats and latency.

pub mod binary;
pub mod http;
pub mod manager;

pub use binary::SingBox;
pub use manager::{SessionStats, SingBoxManager};
