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
  // verify download actually moves bytes
  final dl = await Process.start("curl.exe", ["-s","-o","NUL","-w","code=%{http_code} size=%{size_download} speed=%{speed_download}\n","--proxy","http://$pa","--max-time","25","https://github.com/git-for-windows/git/releases/download/v2.51.0.windows.1/Git-2.51.0-64-bit.exe"]);
  dl.stdout.transform(utf8.decoder).listen(print);
  for (var i=0;i<6;i++) {
    await Future.delayed(Duration(milliseconds:1500));
    final st = await HashVpnCore.stats();
    final raw2 = await HashVpnCore.status();
    print("down_bps=${st["down_bps"]} sess=${st["session_down"]} err=${raw2["last_error"]} api=${raw2["api_base"]}");
  }
  print("dl exit=${await dl.exitCode}");
  print(await HashVpnCore.disconnect());
}

