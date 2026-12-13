import 'dart:io';

import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import 'app_log.dart';

/// Bundles the in-app log buffer + the native sing-box engine log
/// (Android/iOS) into one file and opens the system share sheet.
/// Used by Settings and by the activation page (pre-license, where
/// network failures are the main thing to diagnose).
Future<void> exportDiagnosticsLog() async {
  await AppLog.flush();
  final sb = StringBuffer()
    ..writeln('# HashVPN diagnostic log')
    ..writeln();
  if (Platform.isAndroid || Platform.isIOS) {
    try {
      final native = await const MethodChannel('hashvpn/vpn')
          .invokeMethod<String>('readLogs');
      if (native != null && native.isNotEmpty) {
        sb.writeln('===== sing-box engine log =====');
        sb.writeln(native);
        sb.writeln('===== dart log =====');
      }
    } catch (_) {}
  }
  sb.writeln(AppLog.dump());
  final dir = await Directory.systemTemp.createTemp('hashvpn-logs');
  final f = File('${dir.path}${Platform.pathSeparator}hashvpn-log.txt');
  await f.writeAsString(sb.toString());
  await SharePlus.instance.share(ShareParams(
      files: [XFile(f.path)],
      subject: 'HashVPN 日志',
      text: 'HashVPN 诊断日志'));
}
