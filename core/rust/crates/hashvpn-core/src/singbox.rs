use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::error::{CoreError, Result};
use crate::nodes::{NodeConfig, TransportConfig};

/// Platform-specific tunables for the generated sing-box config.
/// Desktop defaults work as-is; mobile platforms override the tun
/// interface handling via their native tunnel layer.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct ConfigOverrides {
    /// TUN interface name ("" = sing-box default).
    pub tun_interface_name: String,
    /// DNS servers used inside the tunnel. First entry becomes `final`.
    pub dns_servers: Vec<String>,
    /// sing-box log level.
    pub log_level: String,
    /// Clash API endpoint for traffic stats, e.g. "127.0.0.1:9090".
    /// Empty disables the API inbound.
    pub clash_api_address: String,
}

impl Default for ConfigOverrides {
    fn default() -> Self {
        Self {
            tun_interface_name: "hashvpn0".into(),
            dns_servers: vec!["https://1.1.1.1/dns-query".into(), "local".into()],
            log_level: "warn".into(),
            clash_api_address: String::new(),
        }
    }
}

/// Generate a complete sing-box configuration (legacy-compatible JSON
/// format, supported by sing-box 1.11+/1.12+ builds) for `node`.
///
/// The returned value MUST be validated by sing-box itself
/// (`sing-box check -c config.json`) on the platform side before use —
/// structural generation here is not a substitute for core validation.
pub fn generate_config(node: &NodeConfig) -> Result<Value> {
    generate_config_with(node, &ConfigOverrides::default())
}

pub fn generate_config_with(node: &NodeConfig, ov: &ConfigOverrides) -> Result<Value> {
    node.validate()?;

    let mut inbounds = vec![tun_inbound(ov)];
    if !ov.clash_api_address.is_empty() {
        inbounds.push(json!({
            "type": "clash_api",
            "tag": "clash-api",
            "listen": ov.clash_api_address,
        }));
    }

    let dns = dns_section(&ov.dns_servers);
    let outbound = vless_outbound(node)?;

    let config = json!({
        "log": {
            "level": ov.log_level,
            "timestamp": true,
        },
        "dns": dns,
        "inbounds": inbounds,
        "outbounds": [
            outbound,
            { "type": "direct", "tag": "direct" },
            { "type": "block", "tag": "block" },
        ],
        "route": {
            "rules": [
                { "action": "sniff" },
                { "protocol": "dns", "action": "hijack-dns" },
            ],
            "final": "proxy",
            "auto_detect_interface": true,
        },
    });

    validate_config(&config)?;
    Ok(config)
}

fn tun_inbound(ov: &ConfigOverrides) -> Value {
    let mut tun = json!({
        "type": "tun",
        "tag": "tun-in",
        "interface_name": ov.tun_interface_name,
        "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
        "mtu": 9000,
        "auto_route": true,
        "strict_route": true,
        "stack": "mixed",
    });
    if let Some(obj) = tun.as_object_mut() {
        if ov.tun_interface_name.is_empty() {
            obj.remove("interface_name");
        }
    }
    tun
}

fn dns_section(servers: &[String]) -> Value {
    // Legacy dns format: server entries + final. Remote DNS must detour
    // through the proxy so lookups don't leak or loop.
    let entries: Vec<Value> = servers
        .iter()
        .enumerate()
        .map(|(i, s)| {
            if s == "local" {
                json!({ "tag": format!("dns-{i}"), "address": "local" })
            } else {
                json!({
                    "tag": format!("dns-{i}"),
                    "address": s,
                    "detour": "proxy",
                })
            }
        })
        .collect();
    let final_tag = entries
        .last()
        .and_then(|e| e.get("tag"))
        .and_then(|t| t.as_str())
        .unwrap_or("dns-0")
        .to_string();
    json!({
        "servers": entries,
        "rules": [],
        "final": final_tag,
        "strategy": "prefer_ipv4",
        "independent_cache": true,
    })
}

fn vless_outbound(node: &NodeConfig) -> Result<Value> {
    let mut ob = Map::new();
    ob.insert("type".into(), json!("vless"));
    ob.insert("tag".into(), json!("proxy"));
    ob.insert("server".into(), json!(node.server));
    ob.insert("server_port".into(), json!(node.server_port));
    ob.insert("uuid".into(), json!(node.uuid));
    if node.encryption != "none" {
        ob.insert("encryption".into(), json!(node.encryption));
    }
    if let Some(flow) = &node.flow {
        ob.insert("flow".into(), json!(flow));
    }
    if let Some(tls) = &node.tls {
        if tls.enabled {
            let mut t = Map::new();
            t.insert("enabled".into(), json!(true));
            if let Some(sni) = &tls.server_name {
                t.insert("server_name".into(), json!(sni));
            }
            if !tls.alpn.is_empty() {
                t.insert("alpn".into(), json!(tls.alpn));
            }
            if let Some(fp) = &tls.fingerprint {
                t.insert("utls".into(), json!({
                    "enabled": true,
                    "fingerprint": fp,
                }));
            }
            if let Some(r) = &tls.reality {
                let mut reality = Map::new();
                reality.insert("enabled".into(), json!(true));
                reality.insert("public_key".into(), json!(r.public_key));
                if let Some(sid) = &r.short_id {
                    reality.insert("short_id".into(), json!(sid));
                }
                t.insert("reality".into(), Value::Object(reality));
            }
            ob.insert("tls".into(), Value::Object(t));
        }
    }
    if let Some(transport) = transport_json(node)? {
        ob.insert("transport".into(), transport);
    }
    Ok(Value::Object(ob))
}

fn transport_json(node: &NodeConfig) -> Result<Option<Value>> {
    let Some(tr) = &node.transport else {
        return Ok(None);
    };
    Ok(Some(match tr {
        TransportConfig::Tcp { header_type, host, path } => {
            let mut t = Map::new();
            t.insert("type".into(), json!("tcp"));
            if let Some(ht) = header_type {
                if ht != "none" {
                    t.insert("header".into(), json!({ "type": ht }));
                }
            }
            if !host.is_empty() {
                if let Some(h) = t.get_mut("header").and_then(|h| h.as_object_mut()) {
                    h.insert("host".into(), json!(host));
                } else {
                    t.insert("header".into(), json!({ "type": "http", "host": host }));
                }
            }
            if let Some(p) = path {
                t.insert("path".into(), json!(p));
            }
            Value::Object(t)
        }
        TransportConfig::WebSocket { path, headers, max_early_data, early_data_header_name } => {
            let mut t = Map::new();
            t.insert("type".into(), json!("ws"));
            if let Some(p) = path {
                t.insert("path".into(), json!(p));
            }
            if !headers.is_empty() {
                t.insert("headers".into(), json!(headers));
            }
            if let Some(ed) = max_early_data {
                t.insert("max_early_data".into(), json!(ed));
            }
            if let Some(eh) = early_data_header_name {
                t.insert("early_data_header_name".into(), json!(eh));
            }
            Value::Object(t)
        }
        TransportConfig::Grpc { service_name, idle_timeout, ping_timeout } => {
            let mut t = Map::new();
            t.insert("type".into(), json!("grpc"));
            if let Some(s) = service_name {
                t.insert("service_name".into(), json!(s));
            }
            if let Some(i) = idle_timeout {
                t.insert("idle_timeout".into(), json!(i));
            }
            if let Some(p) = ping_timeout {
                t.insert("ping_timeout".into(), json!(p));
            }
            Value::Object(t)
        }
        TransportConfig::HttpUpgrade { host, path } => {
            let mut t = Map::new();
            t.insert("type".into(), json!("httpupgrade"));
            if !host.is_empty() {
                t.insert("host".into(), json!(host));
            }
            if let Some(p) = path {
                t.insert("path".into(), json!(p));
            }
            Value::Object(t)
        }
        TransportConfig::XHttp { path, host, mode } => {
            let mut t = Map::new();
            t.insert("type".into(), json!("xhttp"));
            if let Some(p) = path {
                t.insert("path".into(), json!(p));
            }
            if !host.is_empty() {
                t.insert("host".into(), json!(host));
            }
            if let Some(m) = mode {
                t.insert("mode".into(), json!(m));
            }
            Value::Object(t)
        }
    }))
}

/// Structural validation of the generated config. Full semantic
/// validation is performed by `sing-box check` on the platform side.
fn validate_config(config: &Value) -> Result<()> {
    let obj = config.as_object().ok_or_else(|| {
        CoreError::ConfigGeneration("config is not an object".into())
    })?;
    for key in ["inbounds", "outbounds", "route", "dns"] {
        if !obj.contains_key(key) {
            return Err(CoreError::ConfigGeneration(format!(
                "missing top-level key '{}'",
                key
            )));
        }
    }
    let outbounds = obj["outbounds"]
        .as_array()
        .ok_or_else(|| CoreError::ConfigGeneration("outbounds is not an array".into()))?;
    let has_proxy = outbounds
        .iter()
        .any(|o| o.get("tag").and_then(|t| t.as_str()) == Some("proxy"));
    if !has_proxy {
        return Err(CoreError::ConfigGeneration(
            "no outbound tagged 'proxy'".into(),
        ));
    }
    Ok(())
}

/// Serialize a config to pretty JSON string for transport to
/// platform layers.
pub fn config_to_json(config: &Value) -> Result<String> {
    Ok(serde_json::to_string_pretty(config)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nodes::{RealityConfig, TlsConfig};

    fn reality_node() -> NodeConfig {
        NodeConfig {
            id: "test-reality".into(),
            name: "Test Reality".into(),
            protocol: "vless".into(),
            server: "example.com".into(),
            server_port: 443,
            uuid: "b831381d-6324-4d53-ad4f-8cda48b30811".into(),
            encryption: "none".into(),
            flow: Some("xtls-rprx-vision".into()),
            tls: Some(TlsConfig {
                enabled: true,
                server_name: Some("www.microsoft.com".into()),
                alpn: vec!["h2".into(), "http/1.1".into()],
                fingerprint: Some("chrome".into()),
                reality: Some(RealityConfig {
                    public_key: "publickey==".into(),
                    short_id: Some("abcd".into()),
                }),
                reality_enabled: true,
            }),
            transport: Some(TransportConfig::Tcp {
                header_type: Some("none".into()),
                host: vec![],
                path: None,
            }),
        }
    }

    #[test]
    fn generates_valid_structure() {
        let cfg = generate_config(&reality_node()).unwrap();
        let outbounds = cfg["outbounds"].as_array().unwrap();
        let proxy = outbounds
            .iter()
            .find(|o| o["tag"] == "proxy")
            .expect("proxy outbound");
        assert_eq!(proxy["type"], "vless");
        assert_eq!(proxy["server"], "example.com");
        assert_eq!(proxy["tls"]["reality"]["public_key"], "publickey==");
        assert_eq!(proxy["tls"]["utls"]["fingerprint"], "chrome");
        assert_eq!(proxy["flow"], "xtls-rprx-vision");
        assert_eq!(cfg["inbounds"][0]["type"], "tun");
        assert_eq!(cfg["route"]["final"], "proxy");
    }

    #[test]
    fn plain_tcp_node_has_no_tls() {
        let node = NodeConfig {
            id: "plain".into(),
            name: "Plain".into(),
            protocol: "vless".into(),
            server: "1.2.3.4".into(),
            server_port: 8080,
            uuid: "u".into(),
            encryption: "none".into(),
            flow: None,
            tls: None,
            transport: None,
        };
        let cfg = generate_config(&node).unwrap();
        let proxy = cfg["outbounds"]
            .as_array()
            .unwrap()
            .iter()
            .find(|o| o["tag"] == "proxy")
            .unwrap();
        assert!(proxy.get("tls").is_none());
        assert!(proxy.get("transport").is_none());
    }

    #[test]
    fn ws_transport_maps() {
        let mut node = reality_node();
        node.transport = Some(TransportConfig::WebSocket {
            path: Some("/ws".into()),
            headers: [("Host".to_string(), "cdn.example.com".to_string())]
                .into_iter()
                .collect(),
            max_early_data: None,
            early_data_header_name: None,
        });
        let cfg = generate_config(&node).unwrap();
        let proxy = cfg["outbounds"]
            .as_array()
            .unwrap()
            .iter()
            .find(|o| o["tag"] == "proxy")
            .unwrap();
        assert_eq!(proxy["transport"]["type"], "ws");
        assert_eq!(proxy["transport"]["path"], "/ws");
    }

    #[test]
    fn invalid_node_rejected() {
        let node = NodeConfig {
            id: "bad".into(),
            name: "Bad".into(),
            protocol: "vmess".into(),
            server: "s".into(),
            server_port: 1,
            uuid: "u".into(),
            encryption: "none".into(),
            flow: None,
            tls: None,
            transport: None,
        };
        assert!(generate_config(&node).is_err());
    }
}
