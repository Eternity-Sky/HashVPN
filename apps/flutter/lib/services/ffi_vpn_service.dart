import 'dart:async';
import 'dart:convert';

import '../core/hashvpn_core.dart';
import '../models/node.dart';
import 'vpn_service.dart';

/// Production backend: drives `hashvpn-core` (Rust) through the C ABI.
///
/// Phase 3 status: node catalog, VLESS parsing, sing-box config
/// generation and structural validation all run through real Rust
/// calls. The actual tunnel (TUN/sing-box process) lands in Phase 4+,
/// so [connect] performs full config preflight and then fails loudly —
/// it never reports a connection that does not exist.
class FfiVpnService implements VpnService {
  final _events = StreamController<VpnEvent>.broadcast();

  @override
  Stream<VpnEvent> get events => _events.stream;

  @override
  bool get isMock => false;

  /// Full preflight: node JSON -> sing-box config -> sanity check.
  /// Returns the generated config JSON on success.
  /// Throws [CoreException] on any core failure.
  Future<String> preflightConfig(NodeConfig node) async {
    final configJson = await HashVpnCore.generateConfig(
        jsonEncode(node.toJson()));
    final ok = await HashVpnCore.configSanityCheck(configJson);
    if (!ok) {
      throw const CoreException(
          'generation', 'generated config failed sanity check');
    }
    return configJson;
  }

  @override
  Future<void> connect(NodeConfig node) async {
    // Real Rust calls happen here — config is generated and validated
    // before we report that the tunnel itself is not yet implemented.
    await preflightConfig(node);
    throw const CoreException(
        'internal', 'VPN tunnel not implemented yet (Phase 4+)');
  }

  @override
  Future<void> disconnect() async {}

  @override
  Future<int?> testLatency(NodeConfig node) async => null;

  @override
  void dispose() {
    _events.close();
  }
}
