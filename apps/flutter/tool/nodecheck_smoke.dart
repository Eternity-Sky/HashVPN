// ignore_for_file: avoid_print
// Node-check smoke: start check core, probe N nodes, stop.
// Usage: dart run tool/nodecheck_smoke.dart [count]
import 'dart:convert';

import 'package:hashvpn/core/hashvpn_core.dart';

Future<void> main(List<String> args) async {
  final count = args.isEmpty ? 3 : int.parse(args[0]);
  final raw = await HashVpnCore.nodesJson();
  final cat = jsonDecode(raw) as Map<String, dynamic>;
  final nodes = (cat['nodes'] as List).take(count).toList();
  final mini = jsonEncode({'nodes': nodes});
  print('nodecheck start (${nodes.length} nodes)...');
  final sw = Stopwatch()..start();
  final st = await HashVpnCore.nodecheckStart(mini);
  print('start: $st (${sw.elapsedMilliseconds}ms)');
  for (final n in nodes) {
    final p = await HashVpnCore.nodecheckProbe(jsonEncode(n));
    print('  ${n['id']}: tcp=${p['tcp_rtt_ms']} proxy=${p['proxy_delay_ms']}');
  }
  final sp = Stopwatch()..start();
  final sp2 = await HashVpnCore.nodecheckStop();
  print('stop: $sp2 (${sp.elapsedMilliseconds}ms)');
}
