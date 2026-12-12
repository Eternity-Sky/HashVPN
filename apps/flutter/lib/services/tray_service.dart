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
/// Requires app_icon.ico next to the exe; without it tray mode stays
/// off so dev builds behave normally.
class TrayService with TrayListener, WindowListener {
  TrayService._();
  static final TrayService instance = TrayService._();

  /// Cleanup hook registered by the widget tree (VPN disconnect).
  static Future<void> Function()? beforeExit;

  static bool _active = false;
  static bool get active => _active;

  static Future<void> init() async {
    if (!Platform.isWindows || _active) return;
    try {
      final dir = File(Platform.resolvedExecutable).parent;
      final iconPath = '${dir.path}\\app_icon.ico';
      if (!File(iconPath).existsSync()) return;

      await windowManager.ensureInitialized();
      await windowManager.setPreventClose(true);
      windowManager.addListener(instance);

      await trayManager.setIcon(iconPath);
      await trayManager.setToolTip('HashVPN');
      await trayManager.setContextMenu(Menu(items: [
        MenuItem(key: 'show', label: '显示主窗口'),
        MenuItem(key: 'exit', label: '退出'),
      ]));
      trayManager.addListener(instance);
      _active = true;
    } catch (_) {
      // Tray is best-effort — never block app startup.
    }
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
