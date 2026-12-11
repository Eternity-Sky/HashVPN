import 'dart:async';

import '../models/connection_state.dart';
import '../models/node.dart';
import 'vpn_service.dart';

/// DEBUG-ONLY stand-in for the real tunnel backend.
///
/// It exercises the UI state machine (connecting -> connected ->
/// disconnecting -> disconnected) but performs NO networking and
/// reports ZERO traffic — never fabricated numbers. It exists solely
/// so the interface can be developed before Phase 3 wires the Rust
/// core. Release builds never instantiate this class.
class MockVpnService implements VpnService {
  final _events = StreamController<VpnEvent>.broadcast();
  ConnectionState _state = ConnectionState.disconnected;
  Timer? _connectTimer;

  @override
  Stream<VpnEvent> get events => _events.stream;

  @override
  bool get isMock => true;

  @override
  Future<void> connect(NodeConfig node) async {
    if (_state != ConnectionState.disconnected &&
        _state != ConnectionState.error) {
      return;
    }
    _setState(ConnectionState.connecting);
    _connectTimer = Timer(const Duration(milliseconds: 800), () {
      _setState(ConnectionState.connected);
    });
  }

  @override
  Future<void> disconnect() async {
    _connectTimer?.cancel();
    if (_state == ConnectionState.disconnected) return;
    _setState(ConnectionState.disconnecting);
    _setState(ConnectionState.disconnected);
  }

  @override
  Future<int?> testLatency(NodeConfig node) async => null;

  void _setState(ConnectionState s) {
    _state = s;
    _events.add(VpnStateEvent(s));
  }

  @override
  void dispose() {
    _connectTimer?.cancel();
    _events.close();
  }
}
