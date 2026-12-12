use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::error::{CoreError, Result};
use crate::nodes::{NodeConfig, TransportConfig};

/// How HashVPN exposes the proxy to the OS / apps.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProxyMode {
    /// Local mixed (HTTP+SOCKS) inbound on 127.0.0.1 — the only engine
    /// mode. OS-level capture is handled by the platform layer
    /// (WinINET system proxy on Windows, VpnService on Android).
    Mixed,
    /// TUN inbound — used on platforms where the native layer owns
    /// the tunnel fd (Android VpnService via libbox). Generates a
    /// tun inbound config; the engine itself is platform-provided.
    Tun,
}

impl Default for ProxyMode {
    fn default() -> Self {
        Self::Mixed
    }
}

/// Platform-specific tunables for the generated sing-box config.
/// Desktop defaults work as-is; mobile platforms override the tun
/// interface handling via their native tunnel layer.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct ConfigOverrides {
    /// Engine mode (currently always mixed local proxy).
    pub mode: ProxyMode,
    /// Mixed inbound port (must already be allocated by caller).
    pub mixed_listen_port: u16,
    /// Remote DNS server URLs, e.g. "https://1.1.1.1/dns-query".
    pub dns_servers: Vec<String>,
    /// sing-box log level.
    pub log_level: String,
    /// Clash API listen address "127.0.0.1:port". Empty disables it.
    /// ALWAYS localhost-only with a random secret (see engine::manager).
    pub clash_api_listen: String,
    /// Clash API bearer secret.
    pub clash_api_secret: String,
    /// TUN MTU for ProxyMode::Tun (Android VpnService). 0 = default 1500.
    pub tun_mtu: u16,
}

impl Default for ConfigOverrides {
    fn default() -> Self {
        Self {
            mode: ProxyMode::Mixed,
            // Dev/diagnostic default; the engine always allocates a
            // free port explicitly via ConfigOverrides.
            mixed_listen_port: 2080,
            // Domain-based DoH: IP-literal DoH (e://1.1.1.1) fails the
            // TLS handshake inside sing-box's DNS client; a real
            // hostname gives a valid SNI/cert chain.
            dns_servers: vec!["https://dns.google/dns-query".into()],
            log_level: "warn".into(),
            clash_api_listen: String::new(),
            clash_api_secret: String::new(),
            tun_mtu: 0,
        }
    }
}

/// Generate a complete sing-box configuration for `node`.
///
/// Targets the sing-box **1.14.x** config format:
/// - new DNS server format (`type`-tagged servers)
/// - `experimental.clash_api` (not an inbound anymore)
/// - `route.default_domain_resolver` (required since 1.12)
///
/// The returned value MUST be validated by `sing-box check` on the
/// platform side before use — generation here is not a substitute.
pub fn generate_config(node: &NodeConfig) -> Result<Value> {
    generate_config_with(node, &ConfigOverrides::default())
}

pub fn generate_config_with(node: &NodeConfig, ov: &ConfigOverrides) -> Result<Value> {
    node.validate()?;
    if ov.mode == ProxyMode::Mixed && ov.mixed_listen_port == 0 {
        return Err(CoreError::ConfigGeneration(
            "mixed mode requires mixed_listen_port".into(),
        ));
    }
    if ov.tun_mtu > 9000 {
        return Err(CoreError::ConfigGeneration(
            "tun_mtu unreasonably large".into(),
        ));
    }

    let inbounds = inbounds_section(node, ov)?;
    let dns = dns_section(node, &ov.dns_servers)?;
    let outbound = vless_outbound(node)?;
    // TUN mode needs DNS hijack or tunneled DNS leaks/breaks.
    let mut rules = vec![json!({ "action": "sniff" })];
    if ov.mode == ProxyMode::Tun {
        rules.insert(0, json!({ "protocol": "dns", "action": "hijack-dns" }));
    }

    let mut config = json!({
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
            "default_domain_resolver": "local",
            "rules": rules,
            "final": "proxy",
            "auto_detect_interface": true,
        },
    });

    if !ov.clash_api_listen.is_empty() {
        // Parse "127.0.0.1:19090" — refuse anything non-loopback.
        let (host, port) = ov
            .clash_api_listen
            .rsplit_once(':')
            .ok_or_else(|| {
                CoreError::ConfigGeneration(
                    "clash_api_listen must be host:port".into(),
                )
            })?;
        if host != "127.0.0.1" && host != "localhost" && host != "::1" {
            return Err(CoreError::ConfigGeneration(format!(
                "clash_api must be loopback-only, got '{}'",
                host
            )));
        }
        let obj = config.as_object_mut().unwrap();
        obj.insert(
            "experimental".into(),
            json!({
                "clash_api": {
                    "external_controller": ov.clash_api_listen,
                    "secret": ov.clash_api_secret,
                }
            }),
        );
        let _ = port;
    }

    validate_config(&config)?;
    Ok(config)
}

fn inbounds_section(_node: &NodeConfig, ov: &ConfigOverrides) -> Result<Vec<Value>> {
    match ov.mode {
        ProxyMode::Mixed => Ok(vec![json!({
            "type": "mixed",
            "tag": "mixed-in",
            "listen": "127.0.0.1",
            "listen_port": ov.mixed_listen_port,
        })]),
        ProxyMode::Tun => {
            let mtu = if ov.tun_mtu == 0 { 1500 } else { ov.tun_mtu };
            Ok(vec![json!({
                "type": "tun",
                "tag": "tun-in",
                "address": ["172.19.0.1/30"],
                "mtu": mtu,
                "auto_route": true,
                "strict_route": true,
                "stack": "mixed",
            })])
        }
    }
}

/// sing-box 1.12+ DNS server format. `local` entries map to the
/// system resolver; URL-ish entries map by scheme.
fn dns_server_entry(addr: &str, tag: &str, detour: Option<&str>) -> Value {
    let mut e = Map::new();
    e.insert("tag".into(), json!(tag));
    let (ty, server) = match addr.split_once("://") {
        Some((scheme, rest)) => {
            let (host, _path) = rest.split_once('/').unwrap_or((rest, ""));
            let ty = match scheme {
                "https" => "https",
                "tls" => "tls",
                "quic" => "quic",
                "h3" => "h3",
                "tcp" => "tcp",
                "udp" => "udp",
                "dhcp" => "dhcp",
                other => other,
            };
            (ty, host.to_string())
        }
        None => {
            if addr == "local" {
                ("local", String::new())
            } else {
                ("udp", addr.to_string())
            }
        }
    };
    e.insert("type".into(), json!(ty));
    if !server.is_empty() {
        e.insert("server".into(), json!(server));
    }
    if let Some(d) = detour {
        e.insert("detour".into(), json!(d));
    }
    Value::Object(e)
}

fn dns_section(node: &NodeConfig, servers: &[String]) -> Result<Value> {
    // First entry is the local/system resolver used for bootstrap
    // (resolving the proxy server's own domain) and referenced by
    // route.default_domain_resolver.
    let mut entries = vec![json!({ "type": "local", "tag": "local" })];
    for (i, s) in servers.iter().enumerate() {
        entries.push(dns_server_entry(s, &format!("remote-{i}"), Some("proxy")));
    }
    let final_tag = format!("remote-{}", servers.len().saturating_sub(1));
    let mut rules = Vec::new();
    // Resolve the proxy server's own domain via the local resolver —
    // otherwise DNS would have to go through the proxy that needs the
    // resolution first (bootstrap loop).
    if !node.server.is_empty()
        && node.server.parse::<std::net::IpAddr>().is_err()
    {
        rules.push(json!({
            "domain": [node.server],
            "server": "local",
        }));
    }
    Ok(json!({
        "servers": entries,
        "rules": rules,
        "final": if servers.is_empty() { "local" } else { final_tag.as_str() },
        "strategy": "prefer_ipv4",
    }))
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

/// Generate a diagnostic config holding EVERY node as a named VLESS
/// outbound plus a Clash API. Used by node-check mode: the Clash API
/// `/proxies/{tag}/delay` endpoint measures REAL proxy latency per
/// node without spawning a process per node and without touching the
/// system VPN.
///
/// `proxy_port`/`api_port` must be pre-allocated loopback ports;
/// `api_secret` must be random.
pub fn generate_check_config(
    nodes: &[NodeConfig],
    proxy_port: u16,
    api_listen: &str,
    api_secret: &str,
) -> Result<Value> {
    if nodes.is_empty() {
        return Err(CoreError::ConfigGeneration("empty node list".into()));
    }
    // Tag must be unique — catalog guarantees unique ids, but be safe.
    let mut seen = std::collections::HashSet::new();
    let mut outbounds: Vec<Value> = Vec::new();
    for n in nodes {
        if !seen.insert(n.id.clone()) {
            return Err(CoreError::ConfigGeneration(format!(
                "duplicate node id '{}'",
                n.id
            )));
        }
        let mut ob = vless_outbound(n)?;
        if let Some(o) = ob.as_object_mut() {
            o.insert("tag".into(), json!(n.id));
        }
        outbounds.push(ob);
    }
    outbounds.push(json!({ "type": "direct", "tag": "direct" }));
    outbounds.push(json!({ "type": "block", "tag": "block" }));
    // Selector keeps the "proxy" tag invariant and gives the mixed
    // inbound a working default outbound (first node).
    outbounds.push(json!({
        "type": "selector",
        "tag": "proxy",
        "outbounds": nodes.iter().map(|n| n.id.clone()).collect::<Vec<_>>(),
        "default": nodes[0].id,
        "interrupt_exist_connections": false,
    }));

    let config = json!({
        "log": { "level": "warn", "timestamp": true },
        "dns": {
            "servers": [{ "type": "local", "tag": "local" }],
            "final": "local",
        },
        "inbounds": [{
            "type": "mixed",
            "tag": "mixed-in",
            "listen": "127.0.0.1",
            "listen_port": proxy_port,
        }],
        "outbounds": outbounds,
        "route": {
            "default_domain_resolver": "local",
            // Hijack DNS first: without this, port-53 packets are
            // forwarded as ordinary UDP through the proxy and DNS
            // breaks (or leaks to the upstream resolver).
            "rules": [
                { "protocol": "dns", "action": "hijack-dns" },
                { "action": "sniff" },
            ],
            "final": "proxy",
            "auto_detect_interface": true,
        },
        "experimental": {
            "clash_api": {
                "external_controller": api_listen,
                "secret": api_secret,
            }
        },
    });
    validate_config_pub(&config)?;
    Ok(config)
}

/// Public wrapper for manager-side pre-flight checks.
pub fn validate_config_pub(config: &Value) -> Result<()> {
    validate_config(config)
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
        assert_eq!(cfg["inbounds"][0]["type"], "mixed");
        assert_eq!(cfg["route"]["final"], "proxy");
        assert_eq!(cfg["route"]["default_domain_resolver"], "local");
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
    fn tun_mode_generates_tun_inbound() {
        let ov = ConfigOverrides {
            mode: ProxyMode::Tun,
            ..Default::default()
        };
        let cfg = generate_config_with(&reality_node(), &ov).unwrap();
        let ib = &cfg["inbounds"][0];
        assert_eq!(ib["type"], "tun");
        assert_eq!(ib["auto_route"], true);
        assert_eq!(ib["mtu"], 1500);
        // DNS hijack rule must precede sniff in tun mode.
        let rules = cfg["route"]["rules"].as_array().unwrap();
        assert_eq!(rules[0]["action"], "hijack-dns");
    }

    #[test]
    fn mixed_mode_generates_localhost_inbound() {
        let ov = ConfigOverrides {
            mode: ProxyMode::Mixed,
            mixed_listen_port: 17890,
            clash_api_listen: "127.0.0.1:19090".into(),
            clash_api_secret: "s3cret".into(),
            ..Default::default()
        };
        let cfg = generate_config_with(&reality_node(), &ov).unwrap();
        assert_eq!(cfg["inbounds"][0]["type"], "mixed");
        assert_eq!(cfg["inbounds"][0]["listen"], "127.0.0.1");
        assert_eq!(cfg["inbounds"][0]["listen_port"], 17890);
        assert_eq!(
            cfg["experimental"]["clash_api"]["external_controller"],
            "127.0.0.1:19090"
        );
        assert_eq!(cfg["experimental"]["clash_api"]["secret"], "s3cret");
        // DNS uses the new typed-server format
        assert_eq!(cfg["dns"]["servers"][0]["type"], "local");
        assert_eq!(cfg["dns"]["servers"][1]["type"], "https");
        // bootstrap rule resolves the proxy server via local DNS
        assert_eq!(cfg["dns"]["rules"][0]["server"], "local");
    }

    #[test]
    fn clash_api_rejects_non_loopback() {
        let ov = ConfigOverrides {
            mode: ProxyMode::Mixed,
            mixed_listen_port: 1,
            clash_api_listen: "0.0.0.0:9090".into(),
            clash_api_secret: "x".into(),
            ..Default::default()
        };
        assert!(generate_config_with(&reality_node(), &ov).is_err());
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
