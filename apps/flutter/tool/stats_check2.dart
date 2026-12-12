// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'package:hashvpn/core/hashvpn_core.dart';
void main() async {
  final raw = await HashVpnCore.nodesJson();
  final node = (jsonDecode(raw) as Map)["nodes"][0];
  final res = await HashVpnCore.connect(jsonEncode(node), mode: "system");
  final pa = res["proxy_addr"];
  print("proxy=$pa");
  // big-ish download through proxy, keep it busy ~8s
  final dl = await Process.start("curl.exe", ["-s","-o","NUL","--proxy","http://$pa","--max-time","30","https://speed.hetzner.de/100MB.bin"]);
  for (var i=0;i<8;i++) {
    await Future.delayed(Duration(milliseconds:900));
    final st = await HashVpnCore.stats();
    print("down_bps=${st["down_bps"]} sess_down=${st["session_down"]} total_down=${st["total_down"]}");
  }
  await dl.exitCode;
  print(await HashVpnCore.disconnect());
}
