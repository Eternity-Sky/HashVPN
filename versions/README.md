# Pinned core versions

| Component | Version | Source |
|---|---|---|
| sing-box | v1.14.9 | https://github.com/SagerNet/sing-box/releases/tag/v1.14.9 |
| Go (for libbox builds, Phase 6+) | TODO | pin at libbox build time |
| gomobile (for libbox builds) | TODO | pin at libbox build time |

## sing-box v1.14.9 artifacts

- Windows x64 CLI zip:
  `sing-box-1.14.9-windows-amd64.zip`
  SHA256 `51fe912f6b357aca1863a747e9e521603c922fdc1557eecbef5f1271186c76f1`
  (verified against the release page digest)
- Installed to `vendor/sing-box/` via `tool/fetch_singbox.ps1`
- `vendor/` binaries are git-ignored; the script is the source of truth.
- Build tags observed: `with_gvisor,with_quic,with_dhcp,with_wireguard,
  with_utls,with_acme,with_clash_api,...` — `with_clash_api` present
  (required for traffic stats).
- libbox for Android/iOS/macOS MUST be built from the same tag
  (SagerNet/sing-box @ v1.14.9) — never mix versions.
