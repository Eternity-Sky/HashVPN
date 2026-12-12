// ignore_for_file: avoid_print
// TUN fault-test harness: connects via the REAL ffi path and then
// stays alive so the operator can kill sing-box / hashvpn-tun / this
// process and verify cleanup. Usage: dart run tool/tun_hold.dart
import 'dart:convert';
import 'dart:io';

import 'package:hashvpn/core/hashvpn_core.dart';

Future<void> main() async {
  print('HOLD mode — connect then keep session alive');
  final raw = await HashVpnCore.nodesJson();
  final cat = jsonDecode(raw) as Map<String, dynamic>;
  final node = (cat['nodes'] as List).first;
  final res = await HashVpnCore.connect(jsonEncode(node), mode: 'tun');
  print('connect: ${res['ok'] == true ? 'OK' : res}');
  if (res['ok'] != true) exit(1);
  var i = 0;
  while (true) {
    await Future.delayed(const Duration(seconds: 5));
    final st = await HashVpnCore.stats();
    print('[${++i}] running=${st['running']} '
        'down=${st['down_bps']}B/s up=${st['up_bps']}B/s '
        'sess=${st['session_down']}/${st['session_up']}');
  }
}
