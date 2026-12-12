import 'android_vpn_service.dart';

/// iOS backend: identical Dart-side contract to Android — the Kotlin
/// `hashvpn/vpn` MethodChannel + `hashvpn/vpn_events` EventChannel are
/// implemented natively by `VpnPlugin.swift` (NETunnelProviderManager +
/// Libbox CommandClient for stats/logs). The Rust core still generates
/// the sing-box TUN config; the PacketTunnel extension runs it.
class IosVpnService extends AndroidVpnService {
  IosVpnService();
}
