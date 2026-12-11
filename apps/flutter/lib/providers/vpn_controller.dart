import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/connection_state.dart';
import '../models/node.dart';
import '../models/traffic_stats.dart';
import '../services/vpn_service.dart';
import '../services/vpn_service_factory.dart';

/// Single source of truth for the home screen.
/// All displayed values come from [VpnService] events — the UI never
/// sets connection state optimistically.
class VpnController extends ChangeNotifier {
  VpnController({VpnService? service})
      : _service = service ?? VpnServiceFactory.create() {
    _sub = _service.events.listen(_onEvent);
  }

  final VpnService _service;
  late final StreamSubscription<VpnEvent> _sub;

  ConnectionState _state = ConnectionState.disconnected;
  SpeedSample _speed = SpeedSample.zero;
  TrafficStats _stats = TrafficStats.zero;
  String? _error;
  NodeConfig? _selectedNode;
  int? _latencyMs;
  DateTime? _connectedAt;
  Timer? _tick;

  ConnectionState get state => _state;
  SpeedSample get speed => _speed;
  TrafficStats get stats => _stats;
  String? get error => _error;
  NodeConfig? get selectedNode => _selectedNode;
  int? get latencyMs => _latencyMs;
  bool get isMock => _service.isMock;

  Duration? get duration {
    final at = _connectedAt;
    if (at == null || _state != ConnectionState.connected) return null;
    return DateTime.now().difference(at);
  }

  void _onEvent(VpnEvent e) {
    switch (e) {
      case VpnStateEvent(:final state):
        _state = state;
        _error = null;
        if (state == ConnectionState.connected) {
          _connectedAt = DateTime.now();
          _stats = TrafficStats.zero.copyWith(totalDown: _stats.totalDown, totalUp: _stats.totalUp);
          _tick ??= Timer.periodic(const Duration(seconds: 1), (_) => notifyListeners());
        } else {
          _connectedAt = null;
          _tick?.cancel();
          _tick = null;
          if (state == ConnectionState.disconnected || state == ConnectionState.error) {
            _speed = SpeedSample.zero;
          }
        }
      case VpnStatsEvent(:final speed, :final stats):
        _speed = speed;
        _stats = stats;
      case VpnErrorEvent(:final message):
        _state = ConnectionState.error;
        _error = message;
    }
    notifyListeners();
  }

  Future<void> connect() async {
    final node = _selectedNode;
    if (node == null) {
      _error = 'No node configured';
      notifyListeners();
      return;
    }
    try {
      await _service.connect(node);
    } catch (e) {
      _state = ConnectionState.error;
      _error = e.toString();
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    try {
      await _service.disconnect();
    } catch (e) {
      _error = e.toString();
      notifyListeners();
    }
  }

  Future<void> toggle() async {
    switch (_state) {
      case ConnectionState.disconnected:
      case ConnectionState.error:
        await connect();
      case ConnectionState.connected:
        await disconnect();
      default:
        break; // busy states ignore taps
    }
  }

  Future<void> selectNode(NodeConfig node) async {
    _selectedNode = node;
    _latencyMs = null;
    notifyListeners();
    // Real latency probe lands with the platform layer; the service
    // returns null on failure so the UI shows "--" rather than a fake.
    _latencyMs = await _service.testLatency(node);
    notifyListeners();
  }

  @override
  void dispose() {
    _tick?.cancel();
    _sub.cancel();
    _service.dispose();
    super.dispose();
  }
}
