// CLI smoke test: proves Dart -> hashvpn_ffi.dll -> hashvpn-core works
// outside the Flutter engine too. Run from apps/flutter:
//   dart run tool/ffi_smoke.dart
// ignore_for_file: avoid_print
import 'dart:convert';

import 'package:hashvpn/core/hashvpn_core.dart';

Future<void> main() async {
  final abi = await HashVpnCore.abiVersion();
  final core = await HashVpnCore.coreVersion();
  final raw = await HashVpnCore.nodesJson();
  final cat = jsonDecode(raw) as Map<String, dynamic>;
  final nodes = cat['nodes'] as List;
  final first = nodes.first as Map<String, dynamic>;

  final cfg = await HashVpnCore.generateConfig(jsonEncode(first));
  final ok = await HashVpnCore.configSanityCheck(cfg);

  print('abi_version=$abi');
  print('core_version=$core');
  print('catalog_version=${cat['version']} nodes=${nodes.length}');
  print('default_node=${cat['default_node']}');
  print('first_node=${first['name']} (${first['server']}:${first['server_port']})');
  print('generated_config_bytes=${cfg.length} sanity_ok=$ok');
}
