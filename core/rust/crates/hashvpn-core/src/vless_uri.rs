use percent_encoding::percent_decode_str;
use url::Url;

use crate::error::{CoreError, Result};
use crate::nodes::{NodeConfig, RealityConfig, TlsConfig, TransportConfig};

/// Parse a `vless://` share link into a [`NodeConfig`].
///
/// Covers the parameters used by real VLESS deployments:
/// `encryption`, `flow`, `security` (tls/reality/none), `sni`, `fp`,
/// `alpn`, `pbk`/`sid` (REALITY), `type` (tcp/ws/grpc/httpupgrade/xhttp)
/// plus each transport's own params (`path`, `host`, `serviceName`,
/// `headerType`, `mode`, `ed`/`eh`, ...).
pub fn parse_vless_uri(uri: &str) -> Result<NodeConfig> {
    let url = Url::parse(uri.trim()).map_err(|e| CoreError::VlessParse(e.to_string()))?;
    if url.scheme() != "vless" {
        return Err(CoreError::VlessParse(format!(
            "unsupported scheme '{}'",
            url.scheme()
        )));
    }

    let uuid = url.username().to_string();
    if uuid.is_empty() {
        return Err(CoreError::VlessParse("missing uuid".into()));
    }
    let server = url
        .host_str()
        .ok_or_else(|| CoreError::VlessParse("missing server host".into()))?
        .to_string();
    let server_port = url
        .port()
        .ok_or_else(|| CoreError::VlessParse("missing server port".into()))?;

    let mut node = NodeConfig {
        id: format!("imported-{server}-{server_port}"),
        name: server.clone(),
        protocol: "vless".into(),
        server,
        server_port,
        uuid,
        encryption: "none".into(),
        flow: None,
        tls: None,
        transport: None,
    };

    let mut security = String::new();
    let mut reality_public_key = None;
    let mut reality_short_id = None;
    let mut transport_type = "tcp".to_string();

    for (k, v) in url.query_pairs() {
        let v = v.into_owned();
        match k.as_ref() {
            "encryption" => node.encryption = v,
            "flow" => node.flow = Some(v),
            "security" => security = v,
            "sni" => ensure_tls(&mut node).server_name = Some(v),
            "fp" => ensure_tls(&mut node).fingerprint = Some(v),
            "alpn" => {
                ensure_tls(&mut node).alpn =
                    v.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
            }
            "pbk" => reality_public_key = Some(v),
            "sid" => reality_short_id = Some(v),
            "type" => transport_type = v,
            // transport params and remarks are consumed below / ignored
            _ => {}
        }
    }

    if let Some(frag) = url.fragment() {
        node.name = percent_decode_str(frag).decode_utf8_lossy().into_owned();
    }

    // TLS / REALITY
    if security == "reality" || reality_public_key.is_some() {
        let tls = ensure_tls(&mut node);
        tls.enabled = true;
        tls.reality_enabled = true;
        tls.reality = Some(RealityConfig {
            public_key: reality_public_key.unwrap_or_default(),
            short_id: reality_short_id,
        });
    } else if security == "tls" {
        ensure_tls(&mut node).enabled = true;
    }

    // Transport params
    let qp: std::collections::HashMap<String, String> = url
        .query_pairs()
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    node.transport = build_transport(&transport_type, &qp)?;

    node.validate()?;
    Ok(node)
}

fn ensure_tls(node: &mut NodeConfig) -> &mut TlsConfig {
    node.tls.get_or_insert_with(|| TlsConfig {
        enabled: true,
        server_name: None,
        alpn: Vec::new(),
        fingerprint: None,
        reality: None,
        reality_enabled: false,
    })
}

fn build_transport(
    ty: &str,
    qp: &std::collections::HashMap<String, String>,
) -> Result<Option<TransportConfig>> {
    let get = |k: &str| qp.get(k).cloned();
    let get_list = |k: &str| -> Vec<String> {
        get(k)
            .map(|v| {
                v.split(',')
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default()
    };
    // "header.X-Foo=bar" style custom headers used by ws/httpupgrade.
    let headers = |prefix: &str| -> std::collections::HashMap<String, String> {
        qp.iter()
            .filter_map(|(k, v)| {
                k.strip_prefix(prefix).map(|name| (name.to_string(), v.clone()))
            })
            .collect()
    };

    Ok(Some(match ty {
        "tcp" | "raw" => TransportConfig::Tcp {
            header_type: Some(get("headerType").unwrap_or_else(|| "none".into())),
            host: get_list("host"),
            path: get("path"),
        },
        "ws" | "websocket" => {
            // In VLESS share links `host=` is the WebSocket Host header
            // (not the TCP target — that is the URI authority).
            let mut headers = headers("header.");
            if let Some(h) = get("host") {
                if !headers.contains_key("Host") && !headers.contains_key("host") {
                    headers.insert("Host".into(), h);
                }
            }
            TransportConfig::WebSocket {
                path: get("path"),
                headers,
                max_early_data: get("ed").and_then(|v| v.parse().ok()),
                early_data_header_name: get("eh"),
            }
        }
        "grpc" => TransportConfig::Grpc {
            service_name: get("serviceName"),
            idle_timeout: get("idleTimeout").and_then(|v| v.parse().ok()),
            ping_timeout: get("pingTimeout").and_then(|v| v.parse().ok()),
        },
        "httpupgrade" => TransportConfig::HttpUpgrade {
            host: get_list("host"),
            path: get("path"),
        },
        "xhttp" => TransportConfig::XHttp {
            path: get("path"),
            host: get_list("host"),
            mode: get("mode"),
        },
        other => {
            return Err(CoreError::VlessParse(format!(
                "unsupported transport type '{}'",
                other
            )))
        }
    }))
}

/// Encode a NodeConfig back to a vless:// share link. Useful for tests
/// and for platform layers that prefer URIs over JSON.
pub fn to_vless_uri(node: &NodeConfig) -> String {
    let mut q: Vec<(String, String)> = Vec::new();
    if node.encryption != "none" {
        q.push(("encryption".into(), node.encryption.clone()));
    }
    if let Some(f) = &node.flow {
        q.push(("flow".into(), f.clone()));
    }
    if let Some(t) = &node.tls {
        if t.enabled {
            if t.reality_enabled || t.reality.is_some() {
                q.push(("security".into(), "reality".into()));
            } else {
                q.push(("security".into(), "tls".into()));
            }
            if let Some(s) = &t.server_name {
                q.push(("sni".into(), s.clone()));
            }
            if let Some(fp) = &t.fingerprint {
                q.push(("fp".into(), fp.clone()));
            }
            if !t.alpn.is_empty() {
                q.push(("alpn".into(), t.alpn.join(",")));
            }
            if let Some(r) = &t.reality {
                q.push(("pbk".into(), r.public_key.clone()));
                if let Some(s) = &r.short_id {
                    q.push(("sid".into(), s.clone()));
                }
            }
        }
    }
    if let Some(tr) = &node.transport {
        match tr {
            TransportConfig::Tcp { header_type, host, path } => {
                q.push(("type".into(), "tcp".into()));
                if let Some(h) = header_type {
                    q.push(("headerType".into(), h.clone()));
                }
                if !host.is_empty() {
                    q.push(("host".into(), host.join(",")));
                }
                if let Some(p) = path {
                    q.push(("path".into(), p.clone()));
                }
            }
            TransportConfig::WebSocket { path, headers, .. } => {
                q.push(("type".into(), "ws".into()));
                if let Some(p) = path {
                    q.push(("path".into(), p.clone()));
                }
                if let Some(h) = headers.get("Host").or_else(|| headers.get("host")) {
                    q.push(("host".into(), h.clone()));
                }
            }
            TransportConfig::Grpc { service_name, .. } => {
                q.push(("type".into(), "grpc".into()));
                if let Some(s) = service_name {
                    q.push(("serviceName".into(), s.clone()));
                }
            }
            TransportConfig::HttpUpgrade { host, path } => {
                q.push(("type".into(), "httpupgrade".into()));
                if !host.is_empty() {
                    q.push(("host".into(), host.join(",")));
                }
                if let Some(p) = path {
                    q.push(("path".into(), p.clone()));
                }
            }
            TransportConfig::XHttp { path, host, mode } => {
                q.push(("type".into(), "xhttp".into()));
                if let Some(p) = path {
                    q.push(("path".into(), p.clone()));
                }
                if !host.is_empty() {
                    q.push(("host".into(), host.join(",")));
                }
                if let Some(m) = mode {
                    q.push(("mode".into(), m.clone()));
                }
            }
        }
    }
    let query = q
        .iter()
        .map(|(k, v)| {
            format!(
                "{}={}",
                k,
                percent_encoding::utf8_percent_encode(v, percent_encoding::NON_ALPHANUMERIC)
                    .to_string()
            )
        })
        .collect::<Vec<_>>()
        .join("&");
    let frag = percent_encoding::utf8_percent_encode(&node.name, percent_encoding::NON_ALPHANUMERIC)
        .to_string();
    format!(
        "vless://{}@{}:{}?{}#{}",
        node.uuid, node.server, node.server_port, query, frag
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_minimal_tcp() {
        let uri = "vless://b831381d-6324-4d53-ad4f-8cda48b30811@example.com:443";
        let n = parse_vless_uri(uri).unwrap();
        assert_eq!(n.server, "example.com");
        assert_eq!(n.server_port, 443);
        assert_eq!(n.uuid, "b831381d-6324-4d53-ad4f-8cda48b30811");
        assert!(n.tls.is_none());
        assert!(n.transport.is_some());
    }

    #[test]
    fn parse_reality_ws() {
        let uri = "vless://b831381d-6324-4d53-ad4f-8cda48b30811@example.com:443?\
            encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.microsoft.com&\
            fp=chrome&alpn=h2%2Chttp%2F1.1&pbk=abc123def%3D%3D&sid=ab12cd&\
            type=ws&path=%2Fws&host=cdn.example.com#My%20Node";
        let n = parse_vless_uri(uri).unwrap();
        assert_eq!(n.name, "My Node");
        assert_eq!(n.flow.as_deref(), Some("xtls-rprx-vision"));
        let tls = n.tls.as_ref().unwrap();
        assert!(tls.enabled);
        assert!(tls.reality_enabled);
        let r = tls.reality.as_ref().unwrap();
        assert_eq!(r.public_key, "abc123def==");
        assert_eq!(r.short_id.as_deref(), Some("ab12cd"));
        assert_eq!(tls.server_name.as_deref(), Some("www.microsoft.com"));
        assert_eq!(tls.alpn, vec!["h2", "http/1.1"]);
        match n.transport.as_ref().unwrap() {
            TransportConfig::WebSocket { path, .. } => assert_eq!(path.as_deref(), Some("/ws")),
            other => panic!("expected ws, got {:?}", other),
        }
    }

    #[test]
    fn parse_rejects_non_vless() {
        assert!(parse_vless_uri("https://example.com").is_err());
        assert!(parse_vless_uri("vmess://aaa").is_err());
    }

    #[test]
    fn uri_roundtrip() {
        let uri = "vless://b831381d-6324-4d53-ad4f-8cda48b30811@example.com:443?\
            encryption=none&security=tls&sni=example.com&type=tcp#Node1";
        let n = parse_vless_uri(uri).unwrap();
        let uri2 = to_vless_uri(&n);
        let n2 = parse_vless_uri(&uri2).unwrap();
        assert_eq!(n2.server, n.server);
        assert_eq!(n2.uuid, n.uuid);
        assert_eq!(n2.name, n.name);
        assert_eq!(n2.tls.unwrap().server_name.unwrap(), "example.com");
    }
}
