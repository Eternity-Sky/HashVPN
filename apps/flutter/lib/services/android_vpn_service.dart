import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../core/hashvpn_core.dart';
import '../models/connection_state.dart';
import '../models/node.dart';
import '../models/traffic_stats.dart';
import 'app_log.dart';
import 'vpn_service.dart';

/// Android backend: Rust core generates a TUN-mode sing-box config,
/// the Kotlin side (libbox + VpnService) runs it in-process.
/// No sing-box binary, no system proxy — the VpnService captures
/// all device traffic.
class AndroidVpnService implements VpnService {
  static const _method = MethodChannel('hashvpn/vpn');
  static const _events = EventChannel('hashvpn/vpn_events');

  final _controller = StreamController<VpnEvent>.broadcast();
  StreamSubscription? _sub;

  @override
  bool get isMock => false;

  AndroidVpnService() {
    _sub = _events.receiveBroadcastStream().listen(_onEvent);
  }

  void _onEvent(dynamic raw) {
    if (raw is! Map) return;
    final type = raw['type'];
    switch (type) {
      case 'state':
        final s = raw['state'];
        AppLog.i('vpn', 'state -> $s');
        if (s == 'connected') {
          _controller.add(const VpnStateEvent(VpnState.connected));
        } else if (s == 'disconnected') {
          _controller.add(const VpnStateEvent(VpnState.disconnected));
        } else if (s == 'error') {
          _controller.add(const VpnStateEvent(VpnState.error));
        }
      case 'error':
        AppLog.e('vpn', raw['message']?.toString() ?? 'error');
        _controller.add(VpnErrorEvent(raw['message']?.toString() ?? 'error'));
      case 'stats':
        _controller.add(VpnStatsEvent(
          speed: SpeedSample(
            downBps: (raw['down_bps'] as num?)?.toDouble() ?? 0,
            upBps: (raw['up_bps'] as num?)?.toDouble() ?? 0,
          ),
          stats: TrafficStats(
            totalDown: (raw['down_total'] as num?)?.toInt() ?? 0,
            totalUp: (raw['up_total'] as num?)?.toInt() ?? 0,
          ),
        ));
    }
  }

  @override
  Stream<VpnEvent> get events => _controller.stream;

  @override
  Future<void> connect(NodeConfig node, {bool ruleMode = false}) async {
    _controller.add(const VpnStateEvent(VpnState.connecting));
    try {
      // 1) VPN permission — launches the system consent dialog on first use.
      final ready = await _method.invokeMethod<bool>('prepare') ?? false;
      if (!ready) {
        _controller.add(const VpnStateEvent(VpnState.disconnected));
        _controller.add(const VpnErrorEvent(
            '需要 VPN 权限——授权后请再次点击连接'));
        return;
      }
      // 2) Generate the TUN-mode config via the Rust core.
      final configJson = await HashVpnCore.generateConfig(
        jsonEncode(node.toJson()),
        overridesJson: jsonEncode(
            {'mode': 'tun', 'log_level': 'debug'}),
      );
      // 3) Hand off to the Kotlin service.
      await _method.invokeMethod('connect', {'config': configJson});
    } catch (e) {
      AppLog.e('vpn', e);
      _controller.add(VpnErrorEvent(e.toString()));
      _controller.add(const VpnStateEvent(VpnState.error));
    }
  }

  @override
  Future<void> disconnect() async {
    try {
      await _method.invokeMethod('disconnect');
    } catch (_) {}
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

  @override
  void dispose() {
    _sub?.cancel();
    _controller.close();
  }
}
