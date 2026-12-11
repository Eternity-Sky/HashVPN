# Testing strategy

## Rust core (available now)

```powershell
cd core/rust
cargo test
```

Covers: node catalog validation, VLESS URI parsing (tls/reality/ws/
transports/roundtrip), sing-box config generation invariants.

## Flutter

```powershell
cd apps/flutter
flutter pub get
flutter analyze
flutter test
flutter build <platform>
```

Widget tests live in `apps/flutter/test/` (Phase 2+). Debug builds use
`MockVpnService` which performs no networking and reports zero traffic —
it exists only to exercise the state machine.

## Real-connection acceptance (per phase)

Each network phase must produce actual evidence, not just compile logs:

1. `sing-box check -c generated.json` passes.
2. Tunnel interface exists (`ip link` / `ifconfig` / Windows adapter list).
3. Traffic through tunnel: fetch a known endpoint, observe real bytes
   in Clash API stats.
4. DNS resolves via tunnel (no leak: compare `dig` before/after).
5. Disconnect restores original routes/DNS/system proxy.
6. IPv4 + IPv6 reachability; UDP (e.g. DNS query) works.

## Phase 11 matrix

connect / disconnect / reconnect / TCP / UDP / DNS / IPv4 / IPv6 /
stats accuracy / 30min soak / core crash recovery / network switch /
UI state consistency — per platform.
