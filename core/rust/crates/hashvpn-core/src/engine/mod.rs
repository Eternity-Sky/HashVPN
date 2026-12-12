//! sing-box process engine: binary discovery, config check, process
//! lifecycle, stats and latency.

pub mod binary;
pub mod http;
pub mod job;
pub mod manager;

pub use binary::SingBox;
pub use manager::{alloc_port, random_token, SessionStats, SingBoxManager};
