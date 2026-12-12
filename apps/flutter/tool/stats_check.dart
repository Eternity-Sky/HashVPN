// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'package:hashvpn/core/hashvpn_core.dart';
void main() async {
  final raw = await HashVpnCore.nodesJson();
  final node = (jsonDecode(raw) as Map)["nodes"][0];
  final res = await HashVpnCore.connect(jsonEncode(node), mode: "system");
  print("connect ok=${res["ok"]} proxy=${res["proxy_addr"]}");
  final pa = res["proxy_addr"];
  await Process.run("curl.exe", ["-s","-o","NUL","--proxy","http://$pa","--max-time","20","https://www.baidu.com/"]);
  await Process.run("curl.exe", ["-s","-o","NUL","--proxy","http://$pa","--max-time","20","https://github.com/"]);
  for (var i=0;i<3;i++) {
    final st = await HashVpnCore.stats();
    print("stats: running=${st["running"]} down_bps=${st["down_bps"]} up_bps=${st["up_bps"]} sess=${st["session_down"]}/${st["session_up"]} total=${st["total_down"]}/${st["total_up"]}");
    await Future.delayed(Duration(seconds:1));
  }
  print(await HashVpnCore.disconnect());
}
