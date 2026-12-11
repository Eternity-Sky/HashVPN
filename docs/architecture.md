# HashVPN Architecture

Flutter (UI) + Rust (core logic) + sing-box (proxy engine) + per-platform
native tunnel modules.

## Component roles

| Layer | Responsibility |
|---|---|
| `apps/flutter` | UI only: pages, widgets, state via providers. Never touches sockets/TUN. |
| `core/rust/hashvpn-core` | Node model, VLESS URI parsing, sing-box JSON generation, state/statistics types. Pure Rust, unit-testable, no platform deps. |
| `core/rust/hashvpn-ffi` | C ABI surface (`hashvpn_*` functions) consumed by Flutter (via FRB/dart:ffi) and by native layers. |
| `configs/nodes.json` | Versioned node catalog. Compiled into the core via `include_str!` — single source of truth. |
| `native/android` | Kotlin `VpnService` + libbox `.aar`; receives sing-box config, owns TUN fd. |
| `native/ios` | Swift `NEPacketTunnelProvider` extension + libbox `.xcframework`; config via App Group container. |
| `native/macos` | `NEPacketTunnelProvider` (System Extension) or privileged `tun` mode; libbox xcframework. |
| Desktop (Win/Linux) | `hashvpn-core` orchestrates a bundled `sing-box` child process; sing-box manages TUN/routes/DNS itself. |

## Why Rust does not run sing-box itself

sing-box is a Go program/library. It cannot be linked into Rust. Rust's
job is everything *around* the core: node parsing, config generation,
validation requests (`sing-box check`), stats collection via the Clash
API, connection state machine, reconnect policy, redacted logging.

## Platform tunnel matrix

| Platform | Tunnel mechanism | Core delivery | Stats source |
|---|---|---|---|
| Windows | sing-box `tun` inbound (Wintun), process spawned by Rust host; optional system-proxy mode | sing-box binary bundled or downloaded, version-pinned | Clash API HTTP on localhost |
| Linux | sing-box `tun` inbound (kernel TUN), needs CAP_NET_ADMIN/root | same as Windows | Clash API |
| macOS | `NEPacketTunnelProvider` app extension running libbox (App-Store-safe path); dev fallback: sing-box tun as root | libbox `.xcframework` built from pinned sing-box tag via gomobile | libbox clash API inside extension, exposed via App Group/IPC |
| Android | `VpnService` foreground service + libbox `.aar`; TUN fd passed to core | libbox AAR | libbox clash API / service binder |
| iOS | `NEPacketTunnelProvider` extension + libbox `.xcframework`; separate process & signature | libbox XCFramework | shared App Group container + IPC |

## iOS specifics (verified feasible)

- The packet-tunnel extension is a **separate binary** with its own
  provisioning profile and App Group entitlement.
- Config JSON is written by the host app into the shared App Group
  container; the extension reads it, runs `libbox` validation, then
  starts the core with a TUN fd obtained from `NEPacketTunnelProvider`.
- The host app never links Go code for validation — validation happens
  inside the extension.
- Killing the host app does NOT stop the VPN; lifecycle is owned by
  `NETunnelProviderManager`.

## Android specifics

- `VpnService` must run as a foreground service (API 24+ requirement,
  foreground type `specialUse`/`systemExempted` on API 34+).
- `protect()` socket calls keep sing-box's outbound sockets out of the
  tunnel (loop prevention).
- Always-on VPN and lockdown are system settings, not app code.

## FFI strategy

Phase 1 exposes a plain C ABI (`hashvpn_*`). Phase 3 evaluates
`flutter_rust_bridge` v2 for typed Dart↔Rust bindings across all five
platforms (it handles iOS/Android native builds). The C ABI remains the
stable low-level contract regardless.

## sing-box version policy

Pin one sing-box version for all platforms; record it in
`docs/platform.md`. Desktop uses official binaries; mobile uses libbox
built from the same tag via `gomobile bind`. Do not mix versions —
generated Go API / Swift signatures change between releases.
