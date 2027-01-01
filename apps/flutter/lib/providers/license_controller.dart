import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/app_log.dart';
import '../services/license_service.dart';

enum LicensePhase {
  /// Still reading local license state.
  loading,

  /// No (valid) license — show the activation page.
  needCode,

  /// License verified (online or within offline grace).
  active,

  /// License existed but expired / revoked / unverifiable.
  locked,
}

/// Activation gate: redeem codes against the license worker, persist the
/// license locally, and revalidate periodically. Time-limited codes get
/// their expiry from the server at redeem time; "unlimited" codes have
/// expires_at == null.
class LicenseController extends ChangeNotifier {
  LicenseController({LicenseService? service})
      : _service = service ?? LicenseService();

  final LicenseService _service;

  static const _kCode = 'lic_code';
  static const _kId = 'lic_id';
  static const _kExp = 'lic_exp'; // ms epoch, -1 = unlimited
  static const _kLastOk = 'lic_last_ok';
  static const _kDevice = 'lic_device';

  /// Revalidate every hour while the app runs.
  static const _checkInterval = Duration(hours: 1);

  /// Offline grace: stay usable this long after the last successful
  /// server check before locking.
  static const _offlineGrace = Duration(hours: 72);

  LicensePhase _phase = LicensePhase.loading;
  String? _lockReason;
  String? _code;
  String? _licenseId;
  String? _deviceId;
  int _expiresAt = -1;
  DateTime? _lastOkCheck;
  DateTime? _lastRefreshAt;
  Future<void>? _refreshing;
  Timer? _timer;

  LicensePhase get phase => _phase;
  String? get lockReason => _lockReason;
  String? get code => _code;
  bool get unlimited => _expiresAt < 0;

  /// ms epoch expiry, or null when unlimited.
  int? get expiresAt => unlimited ? null : _expiresAt;

  bool get isActive => _phase == LicensePhase.active;

  /// Stable per-device identifier used for license de-dup: re-redeeming
  /// the same code on the same device returns the existing license
  /// instead of consuming another use.
  Future<String> _loadDeviceId() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final id = await const MethodChannel('hashvpn/vpn')
            .invokeMethod<String>('deviceId');
        if (id != null && id.isNotEmpty) return 'a:$id';
      } catch (_) {}
    }
    if (Platform.isWindows) {
      try {
        final r = await Process.run('reg', [
          'query',
          r'HKLM\SOFTWARE\Microsoft\Cryptography',
          '/v',
          'MachineGuid',
        ]);
        final m = RegExp(r'MachineGuid\s+REG_SZ\s+(\S+)')
            .firstMatch('${r.stdout}');
        if (m != null) return 'w:${m.group(1)}';
      } catch (_) {}
    }
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString(_kDevice);
    if (id == null) {
      final rng = Random.secure();
      id = List.generate(16, (_) => rng.nextInt(256))
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      await prefs.setString(_kDevice, id);
    }
    return id;
  }

  Future<void> init() async {
    _deviceId = await _loadDeviceId();
    final prefs = await SharedPreferences.getInstance();
    _code = prefs.getString(_kCode);
    _licenseId = prefs.getString(_kId);
    _expiresAt = prefs.getInt(_kExp) ?? -1;
    final lastOk = prefs.getInt(_kLastOk);
    _lastOkCheck = lastOk == null ? null : DateTime.fromMillisecondsSinceEpoch(lastOk);

    if (_licenseId == null) {
      _phase = LicensePhase.needCode;
      AppLog.i('lic', 'init -> needCode (no stored license)');
      unawaited(_probeHealth());
      notifyListeners();
      return;
    }
    AppLog.i('lic', 'init -> refresh (license ${_licenseId!.substring(0, 8)}…)');
    unawaited(_probeHealth());
    await refresh();
    _timer ??= Timer.periodic(_checkInterval, (_) => refresh());
  }

  /// Startup liveness probe — logs whether the license server is
  /// reachable so diagnostics can separate "server down" from
  /// "bad code" before any redeem attempt.
  Future<void> _probeHealth() async {
    try {
      await _service.healthError();
    } catch (_) {}
  }

  /// Auto-retry backoff for transport/server failures only. Business
  /// errors (invalid_code, disabled, revoked, max_uses, 4xx) are
  /// final — retrying them just spams the server.
  static const _retryDelays = [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
  ];

  static bool _isRetryable(String code) {
    if (_retryableCodes.contains(code)) return true;
    if (code.startsWith('http_')) {
      final s = int.tryParse(code.substring(5));
      return s != null && s >= 500;
    }
    return false;
  }

  static const _retryableCodes = {
    'dns_failed',
    'connection_timeout',
    'connection_refused',
    'tls_handshake_failed',
    'socket_error',
    'request_timeout',
    'server_unreachable',
    'unknown_error',
  };

  /// Redeem [code]; throws [LicenseException] with a server error code.
  ///
  /// Flow: health gate -> redeem with transport-error backoff
  /// (immediate, +2s, +5s, +15s — 4 attempts max). Business errors
  /// return immediately; a fresh user tap starts a new sequence.
  Future<void> activate(String code) async {
    // Mask the code in logs — never write the full activation code.
    final masked = code.trim().length > 6
        ? '${code.trim().substring(0, 3)}…${code.trim().substring(code.trim().length - 2)}'
        : '***';
    AppLog.i('lic', 'redeem attempt (code $masked)');

    // Health gate: don't burn a redeem request when the server isn't
    // even reachable — the failure would be identical anyway.
    String? healthErr;
    try {
      healthErr = await _service.healthError();
    } catch (_) {
      healthErr = 'unknown_error';
    }
    if (healthErr != null) {
      AppLog.w('lic', 'health gate failed: $healthErr');
      throw const LicenseException('server_unreachable');
    }

    for (var attempt = 0; ; attempt++) {
      try {
        final res =
            await _service.redeem(code.trim(), device: _deviceId ?? '');
        if (!res.ok || res.licenseId == null) {
          AppLog.w('lic', 'redeem rejected: ${res.error ?? 'invalid'}');
          throw LicenseException(res.error ?? 'invalid');
        }
        AppLog.i('lic', 'redeem ok: license=${res.licenseId} '
            'expiresAt=${res.expiresAt}');
        _code = code.trim().toUpperCase();
        _licenseId = res.licenseId;
        _expiresAt = res.expiresAt ?? -1;
        _lastOkCheck = DateTime.now();
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_kCode, _code!);
        await prefs.setString(_kId, _licenseId!);
        await prefs.setInt(_kExp, _expiresAt);
        await prefs.setInt(_kLastOk, _lastOkCheck!.millisecondsSinceEpoch);
        _phase = LicensePhase.active;
        _lockReason = null;
        _timer ??= Timer.periodic(_checkInterval, (_) => refresh());
        notifyListeners();
        return;
      } on LicenseException catch (e) {
        if (_isRetryable(e.code) && attempt < _retryDelays.length) {
          AppLog.w('lic',
              'redeem retry in ${_retryDelays[attempt].inSeconds}s '
              '(attempt ${attempt + 1}, type=${e.code})');
          await Future<void>.delayed(_retryDelays[attempt]);
          continue;
        }
        AppLog.e('lic', 'redeem failed: ${e.code}');
        rethrow;
      } catch (e) {
        AppLog.e('lic', 'redeem failed: $e');
        rethrow;
      }
    }
  }

  /// Ask the server whether the license is still valid. On network
  /// failure, fall back to the offline grace window.
  ///
  /// Debounced: concurrent callers share one in-flight request, and
  /// non-forced calls within [_refreshMinInterval] of the last attempt
  /// are skipped — app-resume events can fire several times per second.
  Future<void> refresh({bool force = false}) {
    final inflight = _refreshing;
    if (inflight != null) return inflight;
    final last = _lastRefreshAt;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < _refreshMinInterval) {
      return Future.value();
    }
    _lastRefreshAt = DateTime.now();
    final f = _doRefresh();
    _refreshing = f;
    return f.whenComplete(() => _refreshing = null);
  }

  static const _refreshMinInterval = Duration(seconds: 30);

  Future<void> _doRefresh() async {
    final id = _licenseId;
    if (id == null) {
      _phase = LicensePhase.needCode;
      notifyListeners();
      return;
    }
    try {
      final res = await _service.check(id);
      if (!res.ok) throw const LicenseException('network');
      AppLog.i('lic', 'check ok: active=${res.active} '
          'revoked=${res.revoked} expiresAt=${res.expiresAt}');
      _lastOkCheck = DateTime.now();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_kLastOk, _lastOkCheck!.millisecondsSinceEpoch);
      if (res.expiresAt != null) {
        _expiresAt = res.expiresAt!;
        await prefs.setInt(_kExp, _expiresAt);
      }
      if (res.active == true) {
        _phase = LicensePhase.active;
        _lockReason = null;
      } else {
        _phase = LicensePhase.locked;
        _lockReason = res.revoked == true ? '授权已被吊销' : '授权已过期';
      }
    } on LicenseException catch (e) {
      // Offline: honor the last known expiry within the grace window.
      AppLog.w('lic', 'check failed: ${e.code}');
      final lastOk = _lastOkCheck;
      final graceOk = lastOk != null &&
          DateTime.now().difference(lastOk) < _offlineGrace;
      final notExpired = unlimited ||
          (_expiresAt > 0 &&
              _expiresAt > DateTime.now().millisecondsSinceEpoch);
      if (graceOk && notExpired) {
        _phase = LicensePhase.active;
        _lockReason = null;
        AppLog.i('lic', 'offline grace: staying active');
      } else {
        _phase = LicensePhase.locked;
        _lockReason = '无法连接授权服务器，请联网后重试';
        AppLog.w('lic', 'locked: grace expired or license expired');
      }
    }
    notifyListeners();
  }

  /// Clear local license (e.g. user wants to redeem a different code).
  Future<void> deactivate() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kCode);
    await prefs.remove(_kId);
    await prefs.remove(_kExp);
    await prefs.remove(_kLastOk);
    _code = null;
    _licenseId = null;
    _expiresAt = -1;
    _lastOkCheck = null;
    _phase = LicensePhase.needCode;
    _lockReason = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

