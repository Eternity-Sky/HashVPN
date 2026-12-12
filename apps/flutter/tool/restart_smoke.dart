// ignore_for_file: avoid_print
// Reproduce node-switch-while-connected: connect node0, then connect
// node1 (restart path), then disconnect. Times each step.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hashvpn/core/hashvpn_core.dart';

Future<void> main() async {
  final raw = await HashVpnCore.nodesJson();
  final cat = jsonDecode(raw) as Map<String, dynamic>;
  final nodes = cat['nodes'] as List;

  var sw = Stopwatch()..start();
  var res = await HashVpnCore.connect(
      jsonEncode(nodes[0]), mode: 'system');
  print('connect[0] ${sw.elapsedMilliseconds}ms ok=${res['ok']} '
      '${res['ok'] == true ? res['proxy_addr'] : res['error']}');
  if (res['ok'] != true) exit(1);

  // simulate stats polling like the app does
  final statsTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
    try {
      final st = await HashVpnCore.stats();
      print('  stats running=${st['running']}');
    } catch (e) {
      print('  stats err $e');
    }
  });

  await Future.delayed(const Duration(seconds: 2));

  sw = Stopwatch()..start();
  res = await HashVpnCore.connect(
      jsonEncode(nodes[1]), mode: 'system');
  print('connect[1] (restart) ${sw.elapsedMilliseconds}ms '
      'ok=${res['ok']} '
      '${res['ok'] == true ? res['proxy_addr'] : res['error']}');

  sw = Stopwatch()..start();
  final d = await HashVpnCore.disconnect();
  print('disconnect ${sw.elapsedMilliseconds}ms $d');
  statsTimer.cancel();
}
