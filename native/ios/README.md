# iOS native layer (Phase 10)

Planned contents:

- `PacketTunnel` app extension target (`NEPacketTunnelProvider`)
- libbox `.xcframework` integration
- App Group container for config + stats IPC
- `NETunnelProviderManager` lifecycle from the host app
- Platform channel between Flutter and extension manager

The extension is a separate process with its own signature — it does
NOT share memory with the Flutter process. See `docs/architecture.md`.

Not yet implemented — Phase 1 scaffold only.
