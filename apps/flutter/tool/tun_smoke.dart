// ignore_for_file: avoid_print
// Generates a TUN-mode sing-box config for manual verification:
//   dart run tool/tun_smoke.dart
import 'dart:convert';
import 'dart:io';

import 'package:hashvpn/core/hashvpn_core.dart';

Future<void> main() async {
  final raw = await HashVpnCore.nodesJson();
  final cat = jsonDecode(raw) as Map<String, dynamic>;
  final node = (cat['nodes'] as List).first;
  final cfg = await HashVpnCore.generateConfig(
    jsonEncode(node),
    overridesJson: jsonEncode({
      'mode': 'tun',
      'tun_interface_name': 'hashvpn0',
      'clash_api_listen': '127.0.0.1:19090',
      'clash_api_secret': 'tun-test-secret',
    }),
  );
  final f = File('${Directory.systemTemp.path}\\hashvpn-tun.json');
  await f.writeAsString(cfg);
  print('wrote ${f.path} (${cfg.length} bytes)');
}
