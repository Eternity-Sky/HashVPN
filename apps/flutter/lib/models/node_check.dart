/// One node's last batch-check outcome. All values are REAL
/// measurements from the Rust core — null means "probe failed",
/// never a guess.
class NodeCheckResult {
  const NodeCheckResult({
    this.tcpRttMs,
    this.proxyDelayMs,
    this.error,
    required this.checkedAt,
  });

  final int? tcpRttMs;
  final int? proxyDelayMs;
  final String? error;
  final int checkedAt; // epoch ms

  Map<String, dynamic> toJson() => {
        'tcp_rtt_ms': tcpRttMs,
        'proxy_delay_ms': proxyDelayMs,
        'error': error,
        'checked_at': checkedAt,
      };

  factory NodeCheckResult.fromJson(Map<String, dynamic> j) =>
      NodeCheckResult(
        tcpRttMs: (j['tcp_rtt_ms'] as num?)?.toInt(),
        proxyDelayMs: (j['proxy_delay_ms'] as num?)?.toInt(),
        error: j['error'] as String?,
        checkedAt: j['checked_at'] as int? ?? 0,
      );
}
