/// Mirrors `hashvpn_core::stats::SpeedSample` / `TrafficStats`.
class TrafficStats {
  const TrafficStats({
    this.sessionDown = 0,
    this.sessionUp = 0,
    this.totalDown = 0,
    this.totalUp = 0,
  });

  final int sessionDown;
  final int sessionUp;
  final int totalDown;
  final int totalUp;

  factory TrafficStats.fromJson(Map<String, dynamic> j) => TrafficStats(
        sessionDown: j['session_down'] as int? ?? 0,
        sessionUp: j['session_up'] as int? ?? 0,
        totalDown: j['total_down'] as int? ?? 0,
        totalUp: j['total_up'] as int? ?? 0,
      );

  TrafficStats copyWith({int? sessionDown, int? sessionUp, int? totalDown, int? totalUp}) =>
      TrafficStats(
        sessionDown: sessionDown ?? this.sessionDown,
        sessionUp: sessionUp ?? this.sessionUp,
        totalDown: totalDown ?? this.totalDown,
        totalUp: totalUp ?? this.totalUp,
      );

  static const zero = TrafficStats();
}

class SpeedSample {
  const SpeedSample({this.downBps = 0, this.upBps = 0});

  final double downBps;
  final double upBps;

  static const zero = SpeedSample();
}
