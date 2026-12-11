# Protocol notes: VLESS -> sing-box mapping

## Node model (`configs/nodes.json`, schema version 1)

```json
{
  "version": 1,
  "default_node": "node-id",
  "nodes": [
    {
      "id": "unique-id",
      "name": "Display Name",
      "protocol": "vless",
      "server": "host.example.com",
      "server_port": 443,
      "uuid": "...",
      "encryption": "none",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "sni.example.com",
        "alpn": ["h2", "http/1.1"],
        "fingerprint": "chrome",
        "reality_enabled": true,
        "reality": { "public_key": "...", "short_id": "..." }
      },
      "transport": { "type": "ws", "path": "/ws", "headers": {} }
    }
  ]
}
```

`transport.type` ∈ `tcp | ws | grpc | httpupgrade | xhttp`.

## VLESS URI import (`vless://`)

`hashvpn_core::vless_uri::parse_vless_uri` handles:

- userinfo UUID, host, port, `#name` fragment
- `encryption`, `flow`
- `security=tls|reality|none`, `sni`, `fp`, `alpn`
- REALITY: `pbk` (public key), `sid` (short id)
- `type` + transport params: `path`, `host`, `serviceName`,
  `headerType`, `mode`, `ed`/`eh`, `header.*` custom headers

## sing-box outbound mapping (legacy-compatible JSON)

| Node field | sing-box outbound field |
|---|---|
| server / server_port / uuid | `server`, `server_port`, `uuid` |
| encryption | `encryption` (omitted when "none") |
| flow | `flow` |
| tls.enabled + server_name | `tls.enabled`, `tls.server_name` |
| alpn | `tls.alpn` |
| fingerprint | `tls.utls.fingerprint` |
| reality | `tls.reality.{enabled,public_key,short_id}` |
| transport tcp | `transport.type=tcp` + `header{type,host}` |
| transport ws | `transport.type=ws` + `path/headers/max_early_data/early_data_header_name` |
| transport grpc | `transport.type=grpc` + `service_name/idle_timeout/ping_timeout` |
| transport httpupgrade | `transport.type=httpupgrade` + `host/path` |
| transport xhttp | `transport.type=xhttp` + `path/host/mode` |

Generated config adds: `tun` inbound (`auto_route`, `strict_route`,
`stack=mixed`, dual-stack addresses), DNS section with remote server
detoured through `proxy` (no DNS leak / no loop), `clash_api` inbound
(optional, for traffic stats), `route.rules` with `sniff` +
`hijack-dns`, `route.final=proxy`, `auto_detect_interface`.

## Validation rules

1. `NodeConfig::validate()` — structural (protocol, required fields,
   REALITY consistency).
2. `NodeCatalog::validate()` — schema version, unique ids, default
   node exists.
3. `singbox::validate_config()` — generated JSON invariants.
4. `sing-box check -c <file>` — authoritative validation, run by the
   platform layer before every start. Phase 1 does not claim config
   correctness until this passes against a real core.

## Security

- Node catalog is embedded, not encrypted; treat UUIDs as sensitive.
- Logs must redact `uuid`, `pbk`-derived material, and full URIs.
- `short_id`/`public_key` are public values but still kept out of logs.
