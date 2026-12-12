import '../models/connection_state.dart';
import '../models/node.dart';
import '../models/traffic_stats.dart';

/// Events pushed by a [VpnService] implementation.
sealed class VpnEvent {
  const VpnEvent();
}

class VpnStateEvent extends VpnEvent {
  const VpnStateEvent(this.state);
  final VpnState state;
}

class VpnStatsEvent extends VpnEvent {
  const VpnStatsEvent({required this.speed, required this.stats});
  final SpeedSample speed;
  final TrafficStats stats;
}

class VpnErrorEvent extends VpnEvent {
  const VpnErrorEvent(this.message);
  final String message;
}

/// Platform-agnostic VPN backend contract.
///
/// Implementations:
/// - `MockVpnService`  鈥?debug-only state simulation, no real tunnel,
///   zero traffic data. Never used in release builds.
/// - `FfiVpnService`   鈥?talks to `hashvpn-core` via FFI (Phase 3+).
abstract class VpnService {
  Stream<VpnEvent> get events;

  /// True only for debug/test doubles. Release builds must return false.
  bool get isMock => false;

  /// Begin connecting with [node]. Must only succeed when the real
  /// tunnel is up; implementations must not fake success.
  /// [ruleMode] selects the routing policy where supported
  /// (global = proxy everything, rule = bypass intranet/CN domains).
  Future<void> connect(NodeConfig node, {bool ruleMode = false});

  Future<void> disconnect();

  /// Measure node latency in ms. Returns null when the probe fails 鈥?  /// callers must distinguish failure from high latency.
  Future<int?> testLatency(NodeConfig node);

  void dispose();
}
