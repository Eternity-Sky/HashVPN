use thiserror::Error;

#[derive(Debug, Error)]
pub enum CoreError {
    #[error("invalid node configuration: {0}")]
    InvalidNode(String),

    #[error("failed to parse VLESS URI: {0}")]
    VlessParse(String),

    #[error("node catalog error: {0}")]
    Catalog(String),

    #[error("sing-box config generation failed: {0}")]
    ConfigGeneration(String),

    #[error("sing-box engine error: {0}")]
    Engine(String),

    #[error("sing-box binary not found")]
    SingBoxMissing,

    #[error("serialization error: {0}")]
    Serialization(#[from] serde_json::Error),
}

pub type Result<T> = std::result::Result<T, CoreError>;
