import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/connection_state.dart';
import '../models/node.dart';
import '../models/traffic_stats.dart';
import '../services/app_log.dart';
import '../services/vpn_service.dart';
import '../services/vpn_service_factory.dart';

/// Single source of truth for the home screen.
/// All displayed values come from [VpnService] events 鈥?the UI never
/// sets connection state optimistically.
class VpnController extends ChangeNotifier {
  VpnController({VpnService? service})
      : _service = service ?? VpnServiceFactory.create() {
    _sub = _service.events.listen(_onEvent);
  }

  final VpnService _service;
  late final StreamSubscription<VpnEvent> _sub;

  VpnState _state = VpnState.disconnected;
  SpeedSample _speed = SpeedSample.zero;
  TrafficStats _stats = TrafficStats.zero;
  String? _error;
  NodeConfig? _selectedNode;
  int? _latencyMs;
  DateTime? _connectedAt;
  Timer? _tick;
  bool _ruleMode = false;

  VpnState get state => _state;
  SpeedSample get speed => _speed;
  TrafficStats get stats => _stats;
  String? get error => _error;
  NodeConfig? get selectedNode => _selectedNode;
  int? get latencyMs => _latencyMs;
  bool get isMock => _service.isMock;
  bool get ruleMode => _ruleMode;

  /// Global = proxy everything; rule = bypass intranet/CN domains.
  /// Applies on next connect — if currently connected, restarts the
  /// session so the new bypass list takes effect immediately.
  void setRuleMode(bool rule) {
    if (_ruleMode == rule) return;
    _ruleMode = rule;
    notifyListeners();
    if (_state == VpnState.connected && _selectedNode != null) {
      _state = VpnState.reconnecting;
      notifyListeners();
      unawaited(_service.connect(_selectedNode!, ruleMode: rule));
    }
  }

  Duration? get duration {
    final at = _connectedAt;
    if (at == null || _state != VpnState.connected) return null;
    return DateTime.now().difference(at);
  }

  void _onEvent(VpnEvent e) {
    switch (e) {
      case VpnStateEvent(:final state):
        if (state != _state) AppLog.i('vpn', 'state -> $state');
        _state = state;
        _error = null;
        if (state == VpnState.connected) {
          _connectedAt = DateTime.now();
          _stats = TrafficStats.zero.copyWith(totalDown: _stats.totalDown, totalUp: _stats.totalUp);
          _tick ??= Timer.periodic(const Duration(seconds: 1), (_) => notifyListeners());
        } else {
          _connectedAt = null;
          _tick?.cancel();
          _tick = null;
          if (state == VpnState.disconnected || state == VpnState.error) {
            _speed = SpeedSample.zero;
          }
        }
      case VpnStatsEvent(:final speed, :final stats):
        _speed = speed;
        _stats = stats;
      case VpnErrorEvent(:final message):
        AppLog.e('vpn', message);
        _state = VpnState.error;
        _error = message;
    }
    notifyListeners();
  }

  Future<void> connect() async {
    final node = _selectedNode;
    if (node == null) {
      _error = '未配置节点';
      notifyListeners();
      return;
    }
    try {
      await _service.connect(node, ruleMode: _ruleMode);
    } catch (e) {
      AppLog.e('vpn', 'connect failed: $e');
      _state = VpnState.error;
      _error = e.toString();
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    try {
      await _service.disconnect();
    } catch (e) {
      AppLog.e('vpn', 'disconnect failed: $e');
      _error = e.toString();
      notifyListeners();
    }
  }

  Future<void> toggle() async {
    switch (_state) {
      case VpnState.disconnected:
      case VpnState.error:
        await connect();
      case VpnState.connected:
        await disconnect();
      default:
        break; // busy states ignore taps
    }
  }

  Future<void> selectNode(NodeConfig node) async {
    final wasConnected = _state == VpnState.connected;
    _selectedNode = node;
    _latencyMs = null;
    notifyListeners();
    // Real latency probe lands with the platform layer; the service
    // returns null on failure so the UI shows "--" rather than a fake.
    _latencyMs = await _service.testLatency(node);
    notifyListeners();
    // Switching nodes while connected restarts the tunnel on the new
    // node — show the reconnecting state so the UI doesn't look dead.
    if (wasConnected) {
      _state = VpnState.reconnecting;
      notifyListeners();
      unawaited(_service.connect(node, ruleMode: _ruleMode));
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    _sub.cancel();
    _service.dispose();
    super.dispose();
  }
}
