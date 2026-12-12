import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

/// Error thrown by [HashVpnCore]. `code` is the stable machine-readable
/// category from the Rust ABI (`invalid_argument`, `catalog`, `parse`,
/// `generation`, `internal`, `library_missing`, `abi_mismatch`).
class CoreException implements Exception {
  const CoreException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'CoreException($code): $message';
}

/// Dart binding for the `hashvpn-ffi` C ABI.
///
/// Design rules (mirrors `core/rust/crates/hashvpn-ffi/src/lib.rs`):
/// - Every `hashvpn_*` string result is freed exactly once via
///   `hashvpn_free_string`.
/// - `hashvpn_core_version` returns a borrowed static 鈥?read but never
///   freed.
/// - Errors arrive as `{"error":{"code","message"}}` JSON and are
///   raised as [CoreException].
/// - All calls run on a worker isolate so the UI thread never blocks.
/// - UI code must go through this class 鈥?raw pointers never escape.
class HashVpnCore {
  HashVpnCore._();

  /// ABI contract this Dart layer was written against.
  static const int expectedAbiVersion = 1;

  /// Test hook: force an explicit library path (or a bogus path to
  /// exercise the missing-library path). Not for production use.
  static String? debugLibraryPathOverride;

  // ---------- library loading ----------

  static DynamicLibrary _open(String? path) {
    try {
      if (path != null && path.isNotEmpty) {
        return DynamicLibrary.open(path);
      }
      final ext = Platform.isWindows
          ? 'dll'
          : Platform.isMacOS
              ? 'dylib'
              : 'so';
      // Android bundles the cdylib as libhashvpn_ffi.so inside the APK.
      final name = Platform.isAndroid
          ? 'libhashvpn_ffi.so'
          : Platform.isIOS
              ? 'libhashvpn_ffi.dylib'
              : 'hashvpn_ffi.$ext';
      // iOS: dlopen needs an absolute path — the dylib ships inside the
      // .app bundle next to the executable.
      if (Platform.isIOS) {
        final bundleDir = File(Platform.resolvedExecutable).parent.path;
        final bundled = File('$bundleDir${Platform.pathSeparator}$name');
        if (bundled.existsSync()) {
          return DynamicLibrary.open(bundled.path);
        }
      }
      // 1) bare name: OS loader search (exe dir on Windows).
      try {
        return DynamicLibrary.open(name);
      } on ArgumentError {
        // fall through to path candidates
      }
      // 2) walk ancestors looking for the cargo target dir 鈥?covers
      //    `flutter test` / `dart run` from apps/flutter.
      var dir = Directory.current;
      for (var i = 0; i < 6; i++) {
        for (final profile in ['debug', 'release']) {
          final candidate = File(
              '${dir.path}${Platform.pathSeparator}core${Platform.pathSeparator}rust${Platform.pathSeparator}target${Platform.pathSeparator}$profile${Platform.pathSeparator}$name');
          if (candidate.existsSync()) {
            return DynamicLibrary.open(candidate.path);
          }
        }
        final parent = dir.parent;
        if (parent.path == dir.path) break;
        dir = parent;
      }
      throw CoreException(
          'library_missing',
          'hashvpn_ffi native library not found '
          '(looked for "$name" next to the executable and in '
          'core/rust/target/{debug,release})');
    } on CoreException {
      rethrow;
    } catch (e) {
      throw CoreException('library_missing', 'failed to load library: $e');
    }
  }

  /// Synchronous availability probe (tests / diagnostics only 鈥?does
  /// not bind any functions).
  static bool probeAvailable([String? path]) {
    try {
      _open(path ?? debugLibraryPathOverride);
      return true;
    } on CoreException {
      return false;
    }
  }

  static Future<T> _run<T>(T Function(_Lib lib) computation) {
    // Capture the override in THIS isolate 鈥?statics are not shared
    // with the worker isolate spawned by Isolate.run.
    final path = debugLibraryPathOverride;
    return Isolate.run(() => computation(_bind(_open(path))));
  }

  /// Like [_run] but decodes the JSON result into a Map.
  static Future<Map<String, dynamic>> _runJson(
          Pointer<Utf8> Function(_Lib lib) f) =>
      _run((lib) {
        final raw = _consume(lib, f(lib));
        final decoded = jsonDecode(raw);
        return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
      });

  // ---------- public API (all async, worker isolate) ----------

  /// ABI contract version; throws [CoreException] on mismatch.
  static Future<int> abiVersion() => _run((lib) {
        final abi = lib.abiVersion();
        if (abi != expectedAbiVersion) {
          throw CoreException(
              'abi_mismatch', 'core ABI $abi != expected $expectedAbiVersion');
        }
        return abi;
      });

  /// hashvpn-core crate version (semver string).
  static Future<String> coreVersion() =>
      _run((lib) => lib.coreVersion().cast<Utf8>().toDartString());

  /// Whether the current process is elevated. Always true off-Windows.
  static Future<bool> isElevated() =>
      _run((lib) => lib.isElevated() != 0);

  /// Embedded node catalog JSON (schema v1).
  static Future<String> nodesJson() => _run((lib) => _consume(lib, lib.nodesJson()));

  /// Build a catalog from share-link text (subscription body).
  static Future<String> catalogFromUris(String text) => _run((lib) {
        final p = text.toNativeUtf8();
        try {
          return _consume(lib, lib.catalogFromUris(p));
        } finally {
          calloc.free(p);
        }
      });

  /// Parse one `vless://` URI 鈫?node JSON.
  static Future<String> parseVless(String uri) => _run((lib) {
        final p = uri.toNativeUtf8();
        try {
          return _consume(lib, lib.parseVless(p));
        } finally {
          calloc.free(p);
        }
      });

  /// NodeConfig JSON 鈫?sing-box config JSON.
  static Future<String> generateConfig(String nodeJson,
          {String? overridesJson}) =>
      _run((lib) {
        final pn = nodeJson.toNativeUtf8();
        try {
          if (overridesJson == null) {
            return _consume(lib, lib.generateConfig(pn));
          }
          final po = overridesJson.toNativeUtf8();
          try {
            return _consume(lib, lib.generateConfigEx(pn, po));
          } finally {
            calloc.free(po);
          }
        } finally {
          calloc.free(pn);
        }
      });

  /// Structural sanity check on a sing-box config JSON. NOT a
  /// replacement for `sing-box check` 鈥?see docs/operations.md.
  static Future<bool> configSanityCheck(String configJson) => _run((lib) {
        final p = configJson.toNativeUtf8();
        try {
          return lib.configSanityCheck(p) == 1;
        } finally {
          calloc.free(p);
        }
      });

  // ---------- sing-box engine session (Phase 4) ----------

  /// sing-box binary probe: {"found":bool,"version":string?}.
  static Future<Map<String, dynamic>> singboxInfo() =>
      _runJson((lib) => lib.singboxInfo());

  /// Start a verified proxy session for [nodeJson].
  /// [mode] is "mixed" (local 127.0.0.1 proxy, Phase 4 dev mode) or
  /// "tun" (full tunnel, needs privileges).
  /// BLOCKS until the proxy passes a real request check — can take
  /// tens of seconds on a slow node. Always call via this async API.
  /// Returns SessionStats-shaped JSON with "ok":true.
  static Future<Map<String, dynamic>> connect(
    String nodeJson, {
    String mode = 'mixed',
  }) =>
      _runJson((lib) {
        final pn = nodeJson.toNativeUtf8();
        final po = '{"mode":"$mode"}'.toNativeUtf8();
        try {
          return lib.connect(pn, po);
        } finally {
          calloc.free(pn);
          calloc.free(po);
        }
      });

  /// Stop the sing-box session and clean up.
  static Future<Map<String, dynamic>> disconnect() =>
      _runJson((lib) => lib.disconnect());

  /// Point-in-time status (no network I/O).
  static Future<Map<String, dynamic>> status() =>
      _runJson((lib) => lib.status());

  /// Poll Clash API for real traffic counters + rates.
  /// Call ~1/second while connected.
  static Future<Map<String, dynamic>> stats() =>
      _runJson((lib) => lib.stats());

  /// Recent sing-box log lines (redacted), newest last.
  static Future<List<String>> logs([int n = 100]) => _run((lib) {
        final raw = _consume(lib, lib.logs(n));
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          return (decoded['lines'] as List? ?? const [])
              .map((e) => e.toString())
              .toList();
        }
        return const <String>[];
      });

  /// Latency probe: {"tcp_rtt_ms":int?,"proxy_rtt_ms":int?}.
  /// proxy_rtt_ms is null unless a session is running.
  static Future<Map<String, dynamic>> latency(String nodeJson) =>
      _runJson((lib) {
        final p = nodeJson.toNativeUtf8();
        try {
          return lib.latency(p);
        } finally {
          calloc.free(p);
        }
      });

  // ---------- node check (Phase 5.5) ----------

  /// Start the all-nodes check core (separate sing-box process,
  /// loopback Clash API). [catalogJson] is the nodes catalog JSON.
  static Future<Map<String, dynamic>> nodecheckStart(String catalogJson) =>
      _runJson((lib) {
        final p = catalogJson.toNativeUtf8();
        try {
          return lib.nodecheckStart(p);
        } finally {
          calloc.free(p);
        }
      });

  /// Probe one node: {"tcp_rtt_ms":int?,"proxy_delay_ms":int?}.
  /// Both null on failure — never fabricated.
  static Future<Map<String, dynamic>> nodecheckProbe(String nodeJson) =>
      _runJson((lib) {
        final p = nodeJson.toNativeUtf8();
        try {
          return lib.nodecheckProbe(p);
        } finally {
          calloc.free(p);
        }
      });

  /// Stop the node-check core.
  static Future<Map<String, dynamic>> nodecheckStop() =>
      _runJson((lib) => lib.nodecheckStop());

  // ---------- helpers (run inside worker isolate) ----------

  static _Lib _bind(DynamicLibrary lib) => _Lib(lib);

  /// Read a `*mut c_char` result, translate {"error":...} into
  /// [CoreException], and free the native string exactly once.
  static String _consume(_Lib lib, Pointer<Utf8> ptr) {
    if (ptr == nullptr) {
      throw const CoreException('internal', 'native call returned null');
    }
    try {
      final raw = ptr.toDartString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic> && decoded.containsKey('error')) {
        final e = decoded['error'];
        if (e is Map<String, dynamic>) {
          throw CoreException(
              e['code']?.toString() ?? 'internal',
              e['message']?.toString() ?? 'unknown error');
        }
        throw CoreException('internal', e.toString());
      }
      return raw;
    } finally {
      lib.freeString(ptr);
    }
  }
}

/// Thin typedef layer over the C ABI. One instance per DynamicLibrary.
class _Lib {
  _Lib(this._lib);

  final DynamicLibrary _lib;

  late final int Function() abiVersion = _lib.lookupFunction<
      Uint32 Function(), int Function()>('hashvpn_abi_version');
  late final int Function() isElevated = _lib.lookupFunction<
      Int32 Function(), int Function()>('hashvpn_is_elevated');
  late final Pointer<Utf8> Function() coreVersion = _lib.lookupFunction<
      Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
      'hashvpn_core_version');
  late final void Function(Pointer<Utf8>) freeString = _lib.lookupFunction<
      Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
      'hashvpn_free_string');
  late final Pointer<Utf8> Function() nodesJson = _lib.lookupFunction<
      Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
      'hashvpn_nodes_json');
  late final Pointer<Utf8> Function(Pointer<Utf8>) catalogFromUris =
      _lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>)>(
          'hashvpn_catalog_from_uris');
  late final Pointer<Utf8> Function(Pointer<Utf8>) parseVless =
      _lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>)>('hashvpn_parse_vless');
  late final Pointer<Utf8> Function(Pointer<Utf8>) generateConfig =
      _lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>)>(
          'hashvpn_generate_config');
  late final Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>)
      generateConfigEx = _lib.lookupFunction<
          Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>)>(
          'hashvpn_generate_config_ex');
  late final int Function(Pointer<Utf8>) configSanityCheck =
      _lib.lookupFunction<Int32 Function(Pointer<Utf8>),
          int Function(Pointer<Utf8>)>('hashvpn_config_sanity_check');
  late final Pointer<Utf8> Function() singboxInfo = _lib.lookupFunction<
      Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
      'hashvpn_singbox_info');
  late final Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>) connect =
      _lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>)>(
          'hashvpn_connect');
  late final Pointer<Utf8> Function() disconnect = _lib.lookupFunction<
      Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
      'hashvpn_disconnect');
  late final Pointer<Utf8> Function() status = _lib.lookupFunction<
      Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
      'hashvpn_status');
  late final Pointer<Utf8> Function() stats = _lib.lookupFunction<
      Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
      'hashvpn_stats');
  late final Pointer<Utf8> Function(int) logs = _lib.lookupFunction<
      Pointer<Utf8> Function(Int32), Pointer<Utf8> Function(int)>(
      'hashvpn_logs');
  late final Pointer<Utf8> Function(Pointer<Utf8>) latency = _lib.lookupFunction<
      Pointer<Utf8> Function(Pointer<Utf8>),
      Pointer<Utf8> Function(Pointer<Utf8>)>('hashvpn_latency');
  late final Pointer<Utf8> Function(Pointer<Utf8>) nodecheckStart =
      _lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>)>('hashvpn_nodecheck_start');
  late final Pointer<Utf8> Function(Pointer<Utf8>) nodecheckProbe =
      _lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>)>('hashvpn_nodecheck_probe');
  late final Pointer<Utf8> Function() nodecheckStop = _lib.lookupFunction<
      Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
      'hashvpn_nodecheck_stop');
}
