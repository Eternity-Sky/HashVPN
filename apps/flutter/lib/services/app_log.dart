import 'dart:collection';

/// In-app ring-buffer log for diagnostics. Everything the user can
/// hit (VPN events, update download, framework errors) lands here so
/// "导出日志" produces a file support can actually read.
class AppLog {
  AppLog._();

  static const _maxLines = 4000;
  static final _lines = ListQueue<String>(_maxLines);

  static void _add(String tag, String msg) {
    final t = DateTime.now().toIso8601String();
    // Multi-line messages (stack traces) stay readable.
    for (final l in msg.split('\n')) {
      _lines.addLast('$t [$tag] $l');
      while (_lines.length > _maxLines) {
        _lines.removeFirst();
      }
    }
  }

  static void i(String tag, String msg) => _add(tag, msg);
  static void w(String tag, String msg) => _add('W/$tag', msg);
  static void e(String tag, Object error, [StackTrace? st]) =>
      _add('E/$tag', '$error${st == null ? '' : '\n$st'}');

  /// Full buffered log as text.
  static String dump() => _lines.join('\n');

  static int get length => _lines.length;
}
