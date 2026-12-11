use serde::{Deserialize, Serialize};

use crate::error::{CoreError, Result};

/// On-disk node catalog schema (`configs/nodes.json`).
///
/// `version` is a schema version, NOT a node count. Bump it when the
/// structure changes; nodes themselves may be updated independently.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NodeCatalog {
    pub version: u32,
    #[serde(default)]
    pub nodes: Vec<NodeConfig>,
    #[serde(default)]
    pub default_node: Option<String>,
}

/// A single proxy node. Fields cover the full VLESS parameter surface
/// seen in real deployments: TLS, REALITY, and all sing-box transports.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct NodeConfig {
    /// Stable unique id, also used by `default_node`.
    pub id: String,
    /// Human-readable name shown in the UI.
    pub name: String,
    /// Protocol; currently only "vless" is supported.
    #[serde(default = "default_protocol")]
    pub protocol: String,
    pub server: String,
    pub server_port: u16,
    /// VLESS UUID.
    pub uuid: String,
    /// VLESS encryption field; almost always "none".
    #[serde(default = "default_encryption")]
    pub encryption: String,
    /// Optional flow, e.g. "xtls-rprx-vision".
    #[serde(default)]
    pub flow: Option<String>,

    #[serde(default)]
    pub tls: Option<TlsConfig>,
    #[serde(default)]
    pub transport: Option<TransportConfig>,
}

fn default_protocol() -> String {
    "vless".into()
}
fn default_encryption() -> String {
    "none".into()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct TlsConfig {
    /// true = TLS, false/absent = plaintext. REALITY sets this true
    /// with `reality` populated instead of certificates.
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub server_name: Option<String>,
    #[serde(default)]
    pub alpn: Vec<String>,
    #[serde(default)]
    pub fingerprint: Option<String>,
    #[serde(default)]
    pub reality: Option<RealityConfig>,
    /// "tls" (real TLS) or "reality". Inferred from `reality` presence
    /// when absent.
    #[serde(default)]
    pub reality_enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct RealityConfig {
    pub public_key: String,
    #[serde(default)]
    pub short_id: Option<String>,
    // Optional private key is NOT stored in client nodes.
}

/// Transport layer. Only fields relevant to sing-box are modelled;
/// unknown keys in source JSON are ignored by serde.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TransportConfig {
    #[serde(rename = "tcp")]
    Tcp {
        #[serde(default)]
        header_type: Option<String>,
        #[serde(default)]
        host: Vec<String>,
        #[serde(default)]
        path: Option<String>,
    },
    #[serde(rename = "ws")]
    WebSocket {
        #[serde(default)]
        path: Option<String>,
        #[serde(default)]
        headers: std::collections::HashMap<String, String>,
        #[serde(default)]
        max_early_data: Option<u32>,
        #[serde(default)]
        early_data_header_name: Option<String>,
    },
    #[serde(rename = "grpc")]
    Grpc {
        #[serde(default)]
        service_name: Option<String>,
        #[serde(default)]
        idle_timeout: Option<u64>,
        #[serde(default)]
        ping_timeout: Option<u64>,
    },
    #[serde(rename = "httpupgrade")]
    HttpUpgrade {
        #[serde(default)]
        host: Vec<String>,
        #[serde(default)]
        path: Option<String>,
    },
    #[serde(rename = "xhttp")]
    XHttp {
        #[serde(default)]
        path: Option<String>,
        #[serde(default)]
        host: Vec<String>,
        #[serde(default)]
        mode: Option<String>,
    },
}

impl NodeConfig {
    pub fn validate(&self) -> Result<()> {
        if self.protocol != "vless" {
            return Err(CoreError::InvalidNode(format!(
                "unsupported protocol '{}'",
                self.protocol
            )));
        }
        if self.server.is_empty() || self.uuid.is_empty() {
            return Err(CoreError::InvalidNode(
                "server and uuid must not be empty".into(),
            ));
        }
        if let Some(t) = &self.tls {
            let reality = t.reality.is_some() || t.reality_enabled;
            if reality {
                let r = t.reality.as_ref().ok_or_else(|| {
                    CoreError::InvalidNode("reality enabled but missing reality config".into())
                })?;
                if r.public_key.is_empty() {
                    return Err(CoreError::InvalidNode(
                        "reality.public_key must not be empty".into(),
                    ));
                }
            }
        }
        Ok(())
    }

    /// Effective REALITY flag: explicit flag or presence of reality block.
    pub fn is_reality(&self) -> bool {
        self.tls
            .as_ref()
            .map(|t| t.reality_enabled || t.reality.is_some())
            .unwrap_or(false)
    }
}

impl NodeCatalog {
    /// Load the catalog embedded at build time from `configs/nodes.json`.
    /// The file is versioned; unknown fields are tolerated for forward
    /// compatibility when nodes are updated independently of releases.
    pub fn embedded() -> Result<Self> {
        const RAW: &str = include_str!("../../../../../configs/nodes.json");
        let catalog: NodeCatalog = serde_json::from_str(RAW)?;
        catalog.validate()?;
        Ok(catalog)
    }

    pub fn validate(&self) -> Result<()> {
        if self.version == 0 {
            return Err(CoreError::Catalog("catalog version must be >= 1".into()));
        }
        let mut seen = std::collections::HashSet::new();
        for node in &self.nodes {
            node.validate()?;
            if !seen.insert(node.id.as_str()) {
                return Err(CoreError::Catalog(format!(
                    "duplicate node id '{}'",
                    node.id
                )));
            }
        }
        if let Some(def) = &self.default_node {
            if !self.nodes.iter().any(|n| &n.id == def) {
                return Err(CoreError::Catalog(format!(
                    "default_node '{}' not found",
                    def
                )));
            }
        }
        Ok(())
    }

    pub fn default_node(&self) -> Option<&NodeConfig> {
        let id = self.default_node.as_deref()?;
        self.nodes.iter().find(|n| n.id == id)
    }

    /// Node selected by UI: explicit pick, else default, else first.
    pub fn selected_node(&self, selected_id: Option<&str>) -> Option<&NodeConfig> {
        if let Some(id) = selected_id {
            if let Some(n) = self.nodes.iter().find(|n| n.id == id) {
                return Some(n);
            }
        }
        self.default_node().or_else(|| self.nodes.first())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_catalog_is_valid() {
        let cat = NodeCatalog::embedded().unwrap();
        assert!(cat.version >= 1);
        for n in &cat.nodes {
            n.validate().unwrap();
        }
    }

    #[test]
    fn duplicate_ids_rejected() {
        let raw = r#"{"version":1,"nodes":[
            {"id":"a","name":"A","server":"s","server_port":443,"uuid":"u"},
            {"id":"a","name":"B","server":"s","server_port":443,"uuid":"u"}
        ]}"#;
        let cat: NodeCatalog = serde_json::from_str(raw).unwrap();
        assert!(cat.validate().is_err());
    }
}
