# Runtime contract — versions, lifecycle, stats, security

Supplements `architecture.md` / `platform.md` with the operational
rules every platform implementation must follow.

## 1. sing-box version policy

- **One sing-box version for all five platforms.** No per-platform drift.
- The pin lives in `versions/sing-box.txt` (single line, exact tag,
  e.g. `v1.x.y`). Mobile libbox is built from the **same git tag**
  via `gomobile bind`; desktop uses official release binaries of the
  same version.
- Toolchain pins live alongside: `versions/go.txt` (Go toolchain),
  `versions/gomobile.txt` (SagerNet/gomobile commit).
- Upgrading = one deliberate change touching all three files + a
  full Phase-11 regression pass. Never bump implicitly.
- Initial pin is decided in Phase 4 after checking the latest stable
  tag and libbox build compatibility; the file will contain `TODO`
  until then and CI/build scripts must fail loudly on `TODO`.

## 2. Unified core version management

- `hashvpn-core` crate version == app version (`0.1.0` now).
- `hashvpn_core_version()` (FFI) returns it; `hashvpn_nodes_json()`
  embeds catalog schema `version`.
- sing-box version is reported by each platform layer at startup and
  surfaced in Settings → About. UI shows `HashVPN x.y.z / core a.b.c /
  sing-box vX.Y.Z`.
- Config schema version (`nodes.json` `version`, sing-box config
  format generation) is negotiated: a mismatch between core and
  platform layer is a hard startup error, never silent fallback.

## 3. Proxy core crash handling

State machine (owned by `hashvpn-core`, driven by platform events):

```
Connected --(core exit / tunnel loss)--> Reconnecting
Reconnecting --(success within budget)--> Connected
Reconnecting --(budget exhausted)-------> Error
Any state ----(user disconnect)---------> Disconnected
```

- Reconnect budget: max **5 attempts**, backoff 1s → 2s → 4s → 8s →
  16s with ±20% jitter. Manual reconnect resets the budget.
- Core exit is detected differently per platform:
  - Desktop: Rust `wait()` on the sing-box child; non-zero exit or
    signal while `Connected` triggers reconnect.
  - Android: `VpnService`/libbox fatal callback; service must
    `stopForeground` + teardown before reporting.
  - iOS/macOS NE: `NETunnelProviderManager` connection status →
    `.invalid`/`.disconnected` while app believes connected.
- Crash logs capture exit code/stderr tail (redacted, see §6) for
  diagnostics; never auto-restart faster than the backoff floor.

## 4. VPN lifecycle

Connect order (all platforms):

1. Select + validate node (core).
2. Generate sing-box config (core).
3. Platform preflight: permission/consent check.
4. `sing-box check -c` (desktop) or libbox validation (mobile/NE).
5. Bring up tunnel (TUN/NE/VpnService).
6. Start core bound to tunnel.
7. Verify: Clash API reachable (desktop) / NE status `.connected`
   (mobile) → emit `Connected`.

Disconnect order (reverse, idempotent — safe to call twice):

1. Stop accepting new flows / mark `Disconnecting`.
2. Stop sing-box core (SIGTERM → grace → SIGKILL on desktop;
   `stopTunnel`/`cancelTunnelWithError` on NE).
3. Release TUN fd / NE tunnel.
4. Restore routes, DNS (`resolv.conf`/systemd-resolved/NE DNS
   settings), system proxy (Windows/macOS if used).
5. Emit `Disconnected`; reset **session** counters, keep **total**
   counters.

App-kill semantics: Android VPN survives UI death (foreground
service); iOS NE survives app death; desktop child process is killed
with the owner (documented, no orphan tunnels).

## 5. DNS & route verification (acceptance checklist)

Per platform, after connect:

- `route print` / `ip route` / `netstat -rn` diff shows tunnel routes;
  physical default route retained for core outbound.
- DNS query test resolves through tunnel (e.g. `nslookup`/`dig`
  against a canary domain; confirm resolver IP belongs to tunnel).
- DNS leak check via external service (e.g. dnsleaktest) — must show
  only tunnel DNS.
- IPv4 AND IPv6: `curl -4` and `curl -6` through tunnel; if the node
  has no IPv6, IPv6 must fail closed (no leak), not silently bypass.
- After disconnect: routes/DNS/system proxy byte-identical to
  pre-connect state (capture baseline before connect in tests).

## 6. Sensitive data & logging

- **Never log**: UUID, REALITY keys, private keys, full share URIs,
  subscription tokens, config JSON containing them.
- `hashvpn-core` logger redacts by field name (`uuid`, `password`,
  `private_key`, `pbk`) and truncates URIs to scheme+host.
- `nodes.json` is a secret asset: it is embedded in the binary, not
  encrypted — obfuscation is NOT confidentiality. Treat device
  compromise as node compromise.
- FFI error strings must not echo input config.
- Subscription URL/token is compiled in but stored in a dedicated
  constant, excluded from logs and crash reports.
- Core stderr captured for diagnostics is passed through the same
  redaction filter before reaching Flutter/logcat/NSLog.

## 7. Traffic statistics semantics

- **Source of truth**: sing-box Clash API (`GET /traffic` gives
  cumulative up/down; `GET /connections` per-connection). Mobile:
  libbox traffic callbacks / Clash API on localhost inside the
  tunnel process. Sampled every **1 s**.
- **Speed** = delta(bytes)/delta(time) between samples → B/s.
- **Session totals** (`session_down/up`): bytes since last
  `Connected`; reset on disconnect.
- **Total totals** (`total_down/up`): cumulative across sessions,
  persisted by the platform layer (file/shared_prefs/UserDefaults)
  and restored on app start.
- UI mapping: "Download/Upload" = current speed; "Total Download/
  Total Upload" = **persisted cumulative totals** (per product spec,
  these survive restarts).
- Unconnected state: speeds = 0, duration = `--`, ping = `--`,
  totals = last persisted values (or 0 on first run).
- Stats must never be synthesized; if the stats channel is
  unavailable the UI shows `--`, not estimates.
