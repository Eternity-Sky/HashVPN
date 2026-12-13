import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../core/hashvpn_core.dart';
import '../models/node_check.dart';

export '../models/node_check.dart' show NodeCheckResult;

/// Batch node detection: spins up ONE sing-box check instance holding
/// every node as a named outbound, then measures each node's real
/// proxy latency through the Clash API delay endpoint. Runs
/// sequentially with a small delay — gentle on the nodes and never
/// touches the active VPN session (separate process/ports).
class NodeCheckService {
  NodeCheckService._();

  static const _prefsKey = 'node_check_v1';
  static bool _running = false;
  static bool get isRunning => _running;

  /// Load persisted results {nodeId: resultJson}.
  static Future<Map<String, NodeCheckResult>> loadResults() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null) return {};
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return map.map((k, v) => MapEntry(
          k, NodeCheckResult.fromJson(v as Map<String, dynamic>)));
    } catch (_) {
      return {};
    }
  }

  static Future<void> _saveResults(Map<String, NodeCheckResult> r) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _prefsKey,
          jsonEncode(r.map((k, v) => MapEntry(k, v.toJson()))));
    } catch (_) {}
  }

  /// Probe every node in [catalogJson] (the catalog JSON string from
  /// the core). [onProgress] gets (done, total). Returns fresh results
  /// for all nodes; previous results are preserved on hard failure.
  static Future<Map<String, NodeCheckResult>> runAll(
    String catalogJson, {
    void Function(int done, int total)? onProgress,
  }) async {
    if (_running) throw StateError('node check already running');
    _running = true;
    try {
      final cat = jsonDecode(catalogJson) as Map<String, dynamic>;
      final nodes = (cat['nodes'] as List).cast<Map<String, dynamic>>();
      // Platforms without a standalone sing-box binary (Android/iOS —
      // VPN runs in-process via libbox) fall back to a TCP connect
      // probe: real RTT to each server, proxy delay stays null.
      try {
        await HashVpnCore.nodecheckStart(catalogJson);
      } catch (_) {
        return await _runTcpFallback(nodes, onProgress: onProgress);
      }
      final results = <String, NodeCheckResult>{};
      var done = 0;
      for (final n in nodes) {
        final id = n['id'] as String? ?? '';
        Map<String, dynamic> probe;
        try {
          probe = await HashVpnCore.nodecheckProbe(jsonEncode(n));
        } catch (e) {
          probe = {'tcp_rtt_ms': null, 'proxy_delay_ms': null};
        }
        final tcp = probe['tcp_rtt_ms'];
        final proxy = probe['proxy_delay_ms'];
        results[id] = NodeCheckResult(
          tcpRttMs: tcp is num ? tcp.toInt() : null,
          proxyDelayMs: proxy is num ? proxy.toInt() : null,
          error: (tcp == null && proxy == null) ? 'unreachable' : null,
          checkedAt: DateTime.now().millisecondsSinceEpoch,
        );
        done++;
        onProgress?.call(done, nodes.length);
        // gentle pacing: ~4 probes/sec max
        await Future.delayed(const Duration(milliseconds: 250));
      }
      await _saveResults(results);
      return results;
    } finally {
      try {
        await HashVpnCore.nodecheckStop();
      } catch (_) {}
      _running = false;
    }
  }

  /// TCP-connect fallback for platforms without a sing-box binary.
  /// Measures real connect RTT to each node's server:port; proxy
  /// delay is left null so the UI labels it "tcp Xms".
  static Future<Map<String, NodeCheckResult>> _runTcpFallback(
    List<Map<String, dynamic>> nodes, {
    void Function(int done, int total)? onProgress,
  }) async {
    final results = <String, NodeCheckResult>{};
    var done = 0;
    for (final n in nodes) {
      final id = n['id'] as String? ?? '';
      final host = n['server'] as String? ?? '';
      final port = (n['server_port'] as num?)?.toInt() ?? 0;
      int? rtt;
      if (host.isNotEmpty && port > 0) {
        final sw = Stopwatch()..start();
        try {
          final s = await Socket.connect(host, port,
              timeout: const Duration(seconds: 5));
          await s.close();
          rtt = sw.elapsedMilliseconds;
        } catch (_) {}
      }
      results[id] = NodeCheckResult(
        tcpRttMs: rtt,
        proxyDelayMs: null,
        error: rtt == null ? 'unreachable' : null,
        checkedAt: DateTime.now().millisecondsSinceEpoch,
      );
      done++;
      onProgress?.call(done, nodes.length);
      await Future.delayed(const Duration(milliseconds: 250));
    }
    await _saveResults(results);
    return results;
  }
}
