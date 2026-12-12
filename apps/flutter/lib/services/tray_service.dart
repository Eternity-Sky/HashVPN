import 'dart:io';

import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

/// Windows system-tray integration.
///
/// - Close button hides the window to the tray (VPN keeps running).
/// - Tray left-click shows the window; right-click opens a menu with
///   显示 / 退出.
/// - 退出 runs [beforeExit] (disconnect → restore system proxy) and
///   then quits the process.
///
/// Requires assets/app_icon.ico bundled via pubspec; init failures are
/// logged and leave the app in normal windowed mode.
class TrayService with TrayListener, WindowListener {
  TrayService._();
  static final TrayService instance = TrayService._();

  /// Cleanup hook registered by the widget tree (VPN disconnect).
  static Future<void> Function()? beforeExit;

  static bool _active = false;
  static bool get active => _active;

  static Future<void> init() async {
    if (!Platform.isWindows || _active) return;
    // tray_manager resolves iconPath under <exe>/data/flutter_assets/,
    // so the icon must be a bundled Flutter asset.
    try {
      await trayManager.setIcon('assets/app_icon.ico');
      await trayManager.setToolTip('HashVPN');
      await trayManager.setContextMenu(Menu(items: [
        MenuItem(key: 'show', label: '显示主窗口'),
        MenuItem(key: 'exit', label: '退出'),
      ]));
      trayManager.addListener(instance);

      await windowManager.ensureInitialized();
      await windowManager.setPreventClose(true);
      windowManager.addListener(instance);
      _active = true;
    } catch (e) {
      _log('tray init failed: $e');
      // Best-effort: never block app startup. preventClose is only
      // set after the tray icon succeeded, so a failure can't strand
      // the window in the tray with no icon.
    }
  }

  static void _log(String msg) {
    try {
      final f = File('${File(Platform.resolvedExecutable).parent.path}'
          '\\tray_debug.log');
      f.writeAsStringSync('$msg\n', mode: FileMode.append);
    } catch (_) {}
  }

  Future<void> _show() async {
    await windowManager.show();
    await windowManager.focus();
  }

  Future<void> _quit() async {
    try {
      await beforeExit?.call();
    } catch (_) {}
    exit(0);
  }

  @override
  void onTrayIconMouseDown() => _show();

  @override
  void onTrayIconRightMouseDown() => trayManager.popUpContextMenu();

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'exit':
        _quit();
      case 'show':
        _show();
    }
  }

  @override
  void onWindowClose() {
    // preventClose keeps the process alive; just hide the window.
    windowManager.hide();
  }
}
