import 'package:flutter/foundation.dart';

import '../models/node.dart';
import 'ffi_vpn_service.dart';
import 'mock_vpn_service.dart';
import 'vpn_service.dart';

/// Selects the VPN backend.
///
/// Debug builds default to [MockVpnService] so the UI can be developed
/// before the Rust core / platform tunnels are wired. Release builds
/// always use [FfiVpnService] — mock data can never reach production.
///
/// Override with `--dart-define=HASHVPN_MOCK=false` to force the real
/// backend even in debug.
class VpnServiceFactory {
  static VpnService create() {
    const forceMock = bool.fromEnvironment('HASHVPN_MOCK', defaultValue: true);
    if (kDebugMode && forceMock) {
      debugPrint('HashVPN: using MockVpnService (debug build)');
      return MockVpnService();
    }
    return FfiVpnService();
  }
}
