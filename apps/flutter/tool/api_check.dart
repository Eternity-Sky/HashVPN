// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'package:hashvpn/core/hashvpn_core.dart';
void main() async {
  final raw = await HashVpnCore.nodesJson();
  final node = (jsonDecode(raw) as Map)["nodes"][0];
  final res = await HashVpnCore.connect(jsonEncode(node), mode: "system");
  print("proxy=${res["proxy_addr"]}");
  await Future.delayed(Duration(seconds:2));
  // find newest config -> api port+secret
  final tmp = Platform.environment["TEMP"]!;
  final dirs = await Directory(tmp).list().where((e)=>e.path.contains("hashvpn-")).toList();
  dirs.sort((a,b)=>b.statSync().modified.compareTo(a.statSync().modified));
  final cfgFile = await Directory(dirs.first.path).list().where((e)=>e.path.endsWith(".json")).first as File;
  final cfg = jsonDecode(await cfgFile.readAsString());
  final api = cfg["experimental"]["clash_api"];
  print("api=${api["external_controller"]} secret=${api["secret"]}");
  final r = await Process.run("curl.exe",["-s","-i","--max-time","8","-H","Authorization: Bearer ${api["secret"]}","http://${api["external_controller"]}/traffic"]);
  print("HTTP ${r.exitCode}:\n${r.stdout}${r.stderr}");
  print(await HashVpnCore.disconnect());
}
