// ignore_for_file: avoid_print
// Isolate disconnect latency: connect then disconnect with NO stats
// polling, then again with polling, to find what makes it slow.
import 'dart:async';
import 'dart:convert';

import 'package:hashvpn/core/hashvpn_core.dart';

Future<void> main() async {
  final raw = await HashVpnCore.nodesJson();
  final cat = jsonDecode(raw) as Map<String, dynamic>;
  final node = (cat['nodes'] as List).first;

  // Round 1: no stats polling
  var sw = Stopwatch()..start();
  var res = await HashVpnCore.connect(jsonEncode(node), mode: 'system');
  print('connect ${sw.elapsedMilliseconds}ms ok=${res['ok']}');
  sw = Stopwatch()..start();
  print('disconnect(no poll) ${sw.elapsedMilliseconds}ms '
      '${await HashVpnCore.disconnect()}');

  // Round 2: with 1s stats polling like the app
  sw = Stopwatch()..start();
  res = await HashVpnCore.connect(jsonEncode(node), mode: 'system');
  print('connect2 ${sw.elapsedMilliseconds}ms ok=${res['ok']}');
  final timer = Timer.periodic(const Duration(seconds: 1), (_) async {
    try {
      await HashVpnCore.stats();
    } catch (_) {}
  });
  await Future.delayed(const Duration(seconds: 3));
  sw = Stopwatch()..start();
  print('disconnect(with poll) ${sw.elapsedMilliseconds}ms '
      '${await HashVpnCore.disconnect()}');
  timer.cancel();
}
