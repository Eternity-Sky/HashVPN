import 'dart:collection';
import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

/// In-app ring-buffer log for diagnostics. Everything the user can
/// hit (VPN events, update download, framework errors) lands here so
/// "导出日志" produces a file support can actually read.
///
/// The buffer is mirrored to SharedPreferences (debounced) so the log
/// survives app restarts — the native engine log is a file and already
/// persists, the Dart side used to lose everything on restart.
class AppLog {
  AppLog._();

  static const _maxLines = 4000;
  static const _persistKey = 'diag_log_v1';
  static final _lines = ListQueue<String>(_maxLines);
  static Timer? _flushTimer;
  static bool _restored = false;

  /// Load the persisted tail into the buffer. Call once at startup.
  static Future<void> restore() async {
    if (_restored) return;
    _restored = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_persistKey);
      if (saved != null && saved.isNotEmpty) {
        for (final l in saved.split('\n')) {
          if (l.isEmpty) continue;
          _lines.addLast(l);
          while (_lines.length > _maxLines) {
            _lines.removeFirst();
          }
        }
      }
    } catch (_) {}
  }

  static void _add(String tag, String msg) {
    final t = DateTime.now().toIso8601String();
    // Multi-line messages (stack traces) stay readable.
    for (final l in msg.split('\n')) {
      _lines.addLast('$t [$tag] $l');
      while (_lines.length > _maxLines) {
        _lines.removeFirst();
      }
    }
    _flushTimer ??= Timer(const Duration(seconds: 2), _flush);
  }

  static Future<void> _flush() async {
    _flushTimer = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      // Persist only the tail — enough for "what happened before the
      // export" without bloating prefs on every flush.
      final lines = _lines.toList();
      final start = lines.length > 1500 ? lines.length - 1500 : 0;
      await prefs.setString(_persistKey, lines.sublist(start).join('\n'));
    } catch (_) {}
  }

  /// Flush pending writes — call before export so the file is current.
  static Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    await _flush();
  }

  static void i(String tag, String msg) => _add(tag, msg);
  static void w(String tag, String msg) => _add('W/$tag', msg);
  static void e(String tag, Object error, [StackTrace? st]) =>
      _add('E/$tag', '$error${st == null ? '' : '\n$st'}');

  /// Full buffered log as text.
  static String dump() => _lines.join('\n');

  static int get length => _lines.length;
}
