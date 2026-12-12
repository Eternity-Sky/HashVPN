import 'dart:async';

import '../models/connection_state.dart';
import '../models/node.dart';
import 'vpn_service.dart';

/// Placeholder backend for platforms without a tunnel implementation
/// yet (Android/iOS). Reports an honest error instead of faking a
/// connection or crashing on a missing native library.
class UnsupportedVpnService implements VpnService {
  final _events = StreamController<VpnEvent>.broadcast();

  UnsupportedVpnService(this.platformName);

  final String platformName;

  @override
  Stream<VpnEvent> get events => _events.stream;

  @override
  bool get isMock => false;

  @override
  Future<void> connect(NodeConfig node, {bool ruleMode = false}) async {
    _events.add(const VpnStateEvent(VpnState.connecting));
    _events.add(VpnErrorEvent(
        '$platformName VPN backend is not implemented yet'));
    _events.add(const VpnStateEvent(VpnState.error));
  }

  @override
  Future<void> disconnect() async {
    _events.add(const VpnStateEvent(VpnState.disconnected));
  }

  @override
  Future<int?> testLatency(NodeConfig node) async => null;

  @override
  void dispose() => _events.close();
}
