// ignore_for_file: avoid_print
// System-proxy mode smoke: connect(mode:'system') -> registry proxy
// -> real requests via system proxy -> disconnect -> proxy cleared.
import 'dart:convert';
import 'dart:io';

import 'package:hashvpn/core/hashvpn_core.dart';

Future<void> main(List<String> args) async {
  final mode = args.isEmpty ? 'system' : args[0];
  print('is_elevated=${await HashVpnCore.isElevated()} mode=$mode');
  final raw = await HashVpnCore.nodesJson();
  final cat = jsonDecode(raw) as Map<String, dynamic>;
  final node = (cat['nodes'] as List).first;
  final sw = Stopwatch()..start();
  final res = await HashVpnCore.connect(jsonEncode(node), mode: mode);
  print('connect ${sw.elapsedMilliseconds}ms: '
      '${res['ok'] == true ? 'OK proxy=${res['proxy_addr']}' : res}');
  if (res['ok'] != true) exit(1);

  await Future.delayed(const Duration(seconds: 1));
  // What did the registry get?
  final key = await Process.run('reg', [
    'query',
    r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
    '/v', 'ProxyServer'
  ]);
  print('registry ProxyServer: ${key.stdout}');

  for (var i = 0; i < 3; i++) {
    final st = await HashVpnCore.stats();
    print('stats[$i] running=${st['running']} '
        'down=${st['down_bps']} up=${st['up_bps']} '
        'sess=${st['session_down']}/${st['session_up']}');
    await Future.delayed(const Duration(seconds: 1));
  }

  // Real request through the SYSTEM proxy (curl honors env/IE settings
  // only via --proxy; read the port from status):
  final st = await HashVpnCore.status();
  final pa = st['proxy_addr'] as String?;
  if (pa != null) {
    final proxy = 'http://$pa';
    for (final u in [
      'http://cp.cloudflare.com/',
      'https://www.gstatic.com/generate_204',
      'https://github.com/',
    ]) {
      final r = await Process.run('curl.exe', [
        '-s', '-o', 'NUL', '-w', '%{http_code} %{time_total}',
        '--max-time', '20', '--proxy', proxy, u
      ]);
      print('via_proxy $u -> ${r.stdout}');
    }
  }

  print('disconnect...');
  print(await HashVpnCore.disconnect());
  await Future.delayed(const Duration(milliseconds: 500));
  final key2 = await Process.run('reg', [
    'query',
    r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
    '/v', 'ProxyEnable'
  ]);
  print('registry ProxyEnable after: ${key2.stdout}');
}
