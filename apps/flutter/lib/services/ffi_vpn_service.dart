import 'dart:async';
import 'dart:convert';

import '../core/hashvpn_core.dart';
import '../models/connection_state.dart';
import '../models/node.dart';
import '../models/traffic_stats.dart';
import 'vpn_service.dart';

/// Production backend: drives `hashvpn-core` (Rust) through the C ABI.
///
/// Phase 4: `connect` performs the full verified flow inside Rust —
/// config generation, `sing-box check`, process spawn, port readiness
/// and a REAL proxied request. Only after that succeeds do we emit
/// [VpnState.connected]. Traffic/speed come from the Clash API polled
/// every second; latency prefers the real proxy RTT.
class FfiVpnService implements VpnService {
  FfiVpnService({this.mode = 'system'});

  /// "system" = mixed local proxy + Windows system proxy (product
  /// default, no admin). "system_rule" variant is selected per-connect
  /// via [connect]'s ruleMode. "mixed" = local proxy only (dev).
  /// "tun" = full tunnel (needs privileges, kept for future use).
  final String mode;

  final _events = StreamController<VpnEvent>.broadcast();
  Timer? _statsTimer;
  NodeConfig? _node;
  int _statFailures = 0;
  int _reconnectAttempts = 0;
  bool _disconnecting = false;
  bool _ruleMode = false;

  static const _maxReconnectAttempts = 5;
  static const _statsInterval = Duration(seconds: 1);

  @override
  Stream<VpnEvent> get events => _events.stream;

  @override
  bool get isMock => false;

  /// Full preflight kept for diagnostics: node JSON -> sing-box
  /// config -> sanity check. connect() does not need it separately —
  /// the Rust engine runs `sing-box check` itself.
  Future<String> preflightConfig(NodeConfig node) async {
    final configJson =
        await HashVpnCore.generateConfig(jsonEncode(node.toJson()));
    final ok = await HashVpnCore.configSanityCheck(configJson);
    if (!ok) {
      throw const CoreException(
          'generation', 'generated config failed sanity check');
    }
    return configJson;
  }

  @override
  Future<void> connect(NodeConfig node, {bool ruleMode = false}) async {
    _disconnecting = false;
    _node = node;
    _ruleMode = ruleMode;
    _reconnectAttempts = 0;
    _statFailures = 0;
    // Stop stats polling during (re)connect: each poll is an FFI
    // call that queues on the core mutex — a slow restart would
    // otherwise back up ~1 call/sec and delay connect/disconnect.
    _statsTimer?.cancel();
    _statsTimer = null;
    // Engine mode: "system"/"system_rule" drive the WinINET proxy;
    // "mixed"/"tun" pass through unchanged for dev/future use.
    final effMode =
        mode == 'system' ? (ruleMode ? 'system_rule' : 'system') : mode;
    // TUN needs elevation: surface the permission phase before the
    // UAC prompt appears inside the native call.
    if (effMode == 'tun' && !await HashVpnCore.isElevated()) {
      _events.add(const VpnStateEvent(VpnState.requestingPermission));
    }
    _events.add(const VpnStateEvent(VpnState.connecting));
    try {
      final res = await HashVpnCore.connect(
        jsonEncode(node.toJson()),
        mode: effMode,
      );
      if (res['ok'] != true) {
        throw CoreException(
            res['error']?['code']?.toString() ?? 'engine',
            res['error']?['message']?.toString() ?? 'connect failed');
      }
      _events.add(const VpnStateEvent(VpnState.connected));
      _startStatsPolling();
    } catch (e) {
      _events.add(VpnErrorEvent(_msg(e)));
      rethrow;
    }
  }

  void _startStatsPolling() {
    _statsTimer?.cancel();
    _statsTimer = Timer.periodic(_statsInterval, (_) => _pollStats());
  }

  Future<void> _pollStats() async {
    try {
      final st = await HashVpnCore.stats();
      _statFailures = 0;
      final running = st['running'] == true;
      if (!running) {
        // sing-box died underneath us — try bounded reconnect.
        await _maybeReconnect();
        return;
      }
      _events.add(VpnStatsEvent(
        speed: SpeedSample(
          downBps: (st['down_bps'] as num?)?.toDouble() ?? 0,
          upBps: (st['up_bps'] as num?)?.toDouble() ?? 0,
        ),
        stats: TrafficStats(
          sessionDown: (st['session_down'] as num?)?.toInt() ?? 0,
          sessionUp: (st['session_up'] as num?)?.toInt() ?? 0,
          totalDown: (st['total_down'] as num?)?.toInt() ?? 0,
          totalUp: (st['total_up'] as num?)?.toInt() ?? 0,
        ),
      ));
    } catch (_) {
      // Transient stats failure — tolerate a few before reconnecting.
      if (++_statFailures >= 5 && !_disconnecting) {
        await _maybeReconnect();
      }
    }
  }

  Future<void> _maybeReconnect() async {
    final node = _node;
    if (node == null || _disconnecting) return;
    if (_reconnectAttempts >= _maxReconnectAttempts) {
      _events.add(const VpnErrorEvent('connection lost'));
      _events.add(const VpnStateEvent(VpnState.disconnected));
      _statsTimer?.cancel();
      return;
    }
    _reconnectAttempts++;
    _events.add(const VpnStateEvent(VpnState.reconnecting));
    // Pause stats polling while the core mutex is busy restarting.
    _statsTimer?.cancel();
    _statsTimer = null;
    // Linear-ish backoff: 1s,2s,3s... capped at 5s.
    await Future.delayed(
        Duration(seconds: _reconnectAttempts.clamp(1, 5)));
    try {
      final effMode =
          mode == 'system' ? (_ruleMode ? 'system_rule' : 'system') : mode;
      await HashVpnCore.connect(
        jsonEncode(node.toJson()),
        mode: effMode,
      );
      _reconnectAttempts = 0;
      _statFailures = 0;
      _events.add(const VpnStateEvent(VpnState.connected));
      _startStatsPolling();
    } catch (_) {
      if (_reconnectAttempts >= _maxReconnectAttempts) {
        _events.add(const VpnErrorEvent('reconnect failed'));
        _events.add(const VpnStateEvent(VpnState.disconnected));
        _statsTimer?.cancel();
      } else {
        _maybeReconnect();
      }
    }
  }

  @override
  Future<void> disconnect() async {
    _disconnecting = true;
    _statsTimer?.cancel();
    _statsTimer = null;
    _events.add(const VpnStateEvent(VpnState.disconnecting));
    try {
      await HashVpnCore.disconnect();
    } catch (_) {
      // Best-effort: the process may already be gone.
    }
    _disconnecting = false;
    _node = null;
    _events.add(const VpnStateEvent(VpnState.disconnected));
  }

  @override
  Future<int?> testLatency(NodeConfig node) async {
    try {
      final r = await HashVpnCore.latency(jsonEncode(node.toJson()));
      // Prefer real proxy RTT; fall back to TCP RTT. Never fabricate.
      final proxy = r['proxy_rtt_ms'];
      if (proxy is num) return proxy.toInt();
      final tcp = r['tcp_rtt_ms'];
      if (tcp is num) return tcp.toInt();
      return null;
    } catch (_) {
      return null;
    }
  }

  String _msg(Object e) {
    if (e is CoreException) return '${e.code}: ${e.message}';
    return e.toString();
  }

  @override
  void dispose() {
    _statsTimer?.cancel();
    _events.close();
  }
}
