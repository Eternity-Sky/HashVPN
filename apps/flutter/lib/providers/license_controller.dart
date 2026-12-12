import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  /// Offline master codes: redeeming one skips the server entirely and
  /// issues a local permanent license (`local-` prefixed id, which
  /// [refresh] treats as always-valid). Keep in sync with MASTER_CODES
  /// in worker/src/index.js.
  static const _masterCodes = {'CB_X2_JUN_123'};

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
      notifyListeners();
      return;
    }
    await refresh();
    _timer ??= Timer.periodic(_checkInterval, (_) => refresh());
  }

  /// Redeem [code]; throws [LicenseException] with a server error code.
  Future<void> activate(String code) async {
    final normalized = code.trim().toUpperCase();
    if (_masterCodes.contains(normalized)) {
      await _activateOffline(normalized);
      return;
    }
    final res = await _service.redeem(normalized, device: _deviceId ?? '');
    if (!res.ok || res.licenseId == null) {
      throw LicenseException(res.error ?? 'invalid');
    }
    _code = normalized;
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
  }

  /// Master-code path: permanent local license, no server round-trip.
  Future<void> _activateOffline(String code) async {
    final rng = Random.secure();
    _code = code;
    _licenseId =
        'local-${List.generate(16, (_) => rng.nextInt(256)).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    _expiresAt = -1;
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
  }

  /// Ask the server whether the license is still valid. On network
  /// failure, fall back to the offline grace window.
  Future<void> refresh() async {
    final id = _licenseId;
    if (id == null) {
      _phase = LicensePhase.needCode;
      notifyListeners();
      return;
    }
    // Offline master-code licenses are permanent and need no check.
    if (id.startsWith('local-')) {
      _phase = LicensePhase.active;
      _lockReason = null;
      notifyListeners();
      return;
    }
    try {
      final res = await _service.check(id);
      if (!res.ok) throw const LicenseException('network');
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
    } on LicenseException {
      // Offline: honor the last known expiry within the grace window.
      final lastOk = _lastOkCheck;
      final graceOk = lastOk != null &&
          DateTime.now().difference(lastOk) < _offlineGrace;
      final notExpired = unlimited ||
          (_expiresAt > 0 &&
              _expiresAt > DateTime.now().millisecondsSinceEpoch);
      if (graceOk && notExpired) {
        _phase = LicensePhase.active;
        _lockReason = null;
      } else {
        _phase = LicensePhase.locked;
        _lockReason = '无法连接授权服务器，请联网后重试';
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

