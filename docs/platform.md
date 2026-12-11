# Platform notes

## Build toolchain requirements (planned)

| Platform | Host | Toolchain |
|---|---|---|
| Windows | Windows | Flutter Windows desktop, Rust `x86_64-pc-windows-msvc`, Wintun.dll, sing-box windows-amd64 binary |
| Linux | Linux | Flutter Linux desktop, Rust gnu target, `libcap`/`tun` device, sing-box linux binary |
| macOS | macOS | Flutter macOS, Rust `aarch64/x86_64-apple-darwin`, Xcode, libbox xcframework, NE entitlement |
| Android | any | Flutter, Android SDK/NDK, Rust `aarch64-linux-android` etc., Kotlin, libbox aar |
| iOS | macOS | Flutter, Xcode, Rust `aarch64-apple-ios` etc., Swift extension target, App Groups, libbox xcframework |

## sing-box pinning

TODO(Phase 4): record exact sing-box version + gomobile + Go toolchain
commit used for libbox builds here once integration begins.

Candidate reference points observed during research (verify at pin time):
sing-box 1.12+ config format transition; community plugins pin ~v1.14.x.

## Permission model

- Windows: TUN needs admin or signed service; Wintun driver install.
- Linux: `CAP_NET_ADMIN` + `/dev/net/tun`; DNS via resolv.conf or
  systemd-resolved stub.
- macOS NE: user consent via `NETunnelProviderManager` save; no root.
- Android: `VpnService.prepare()` consent dialog; foreground service.
- iOS: `NETunnelProviderManager` save prompts for VPN configuration.

## Loop prevention

- sing-box `auto_detect_interface` binds outbound sockets to the
  physical interface; Android additionally uses `VpnService.protect()`.
- Clash API binds to localhost only; never exposed on TUN.

## Known risks

- iOS extension is a separate process/signature — config passing and
  stats IPC must be designed before Phase 10.
- macOS NE requires Apple Developer account for real device testing.
- Flutter SDK is not installed on the current dev machine (Phase 1
  verification limited to Rust side + source review).
