import 'dart:async';

import '../models/connection_state.dart';
import '../models/node.dart';
import 'vpn_service.dart';

/// DEBUG-ONLY stand-in for the real tunnel backend.
///
/// It exercises the UI state machine (connecting -> connected ->
/// disconnecting -> disconnected) but performs NO networking and
/// reports ZERO traffic 鈥?never fabricated numbers. It exists solely
/// so the interface can be developed before Phase 3 wires the Rust
/// core. Release builds never instantiate this class.
class MockVpnService implements VpnService {
  final _events = StreamController<VpnEvent>.broadcast();
  VpnState _state = VpnState.disconnected;
  Timer? _connectTimer;

  @override
  Stream<VpnEvent> get events => _events.stream;

  @override
  bool get isMock => true;

  @override
  Future<void> connect(NodeConfig node, {bool ruleMode = false}) async {
    if (_state != VpnState.disconnected &&
        _state != VpnState.error) {
      return;
    }
    _setState(VpnState.connecting);
    _connectTimer = Timer(const Duration(milliseconds: 800), () {
      _setState(VpnState.connected);
    });
  }

  @override
  Future<void> disconnect() async {
    _connectTimer?.cancel();
    if (_state == VpnState.disconnected) return;
    _setState(VpnState.disconnecting);
    _setState(VpnState.disconnected);
  }

  @override
  Future<int?> testLatency(NodeConfig node) async => null;

  void _setState(VpnState s) {
    _state = s;
    _events.add(VpnStateEvent(s));
  }

  @override
  void dispose() {
    _connectTimer?.cancel();
    _events.close();
  }
}
