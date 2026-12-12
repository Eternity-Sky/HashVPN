// ignore_for_file: avoid_print
// End-to-end TUN smoke test through the REAL app path:
//   Dart -> hashvpn_ffi.dll -> UAC helper -> sing-box TUN -> system net
// Usage: dart run tool/tun_connect_smoke.dart [node_index]
import 'dart:convert';
import 'dart:io';

import 'package:hashvpn/core/hashvpn_core.dart';

Future<void> main(List<String> args) async {
  final idx = args.isEmpty ? 0 : int.parse(args[0]);
  print('is_elevated=${await HashVpnCore.isElevated()}');
  final raw = await HashVpnCore.nodesJson();
  final cat = jsonDecode(raw) as Map<String, dynamic>;
  final nodes = cat['nodes'] as List;
  final node = nodes[idx];
  print('connecting node[$idx] ${node['name']} mode=tun ...');
  final sw = Stopwatch()..start();
  final res = await HashVpnCore.connect(jsonEncode(node), mode: 'tun');
  print('connect result in ${sw.elapsedMilliseconds}ms: '
      '${res['ok'] == true ? 'OK' : res}');
  if (res['ok'] != true) exit(1);

  // Let traffic flow, then sample stats twice.
  await Future.delayed(const Duration(seconds: 2));
  for (var i = 0; i < 3; i++) {
    final st = await HashVpnCore.stats();
    print('stats[$i] running=${st['running']} '
        'down=${st['down_bps']}B/s up=${st['up_bps']}B/s '
        'sess_down=${st['session_down']} sess_up=${st['session_up']}');
    await Future.delayed(const Duration(seconds: 1));
  }

  print('disconnecting...');
  final d = await HashVpnCore.disconnect();
  print('disconnect: $d');
  await Future.delayed(const Duration(seconds: 1));
  final after = await HashVpnCore.status();
  print('status after: running=${after['running']}');
}
