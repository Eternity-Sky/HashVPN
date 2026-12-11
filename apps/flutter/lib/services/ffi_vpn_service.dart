import '../models/node.dart';
import 'vpn_service.dart';

/// Production backend: drives `hashvpn-core` (Rust) through FFI and
/// the platform tunnel layer.
///
/// Phase 1 status: the C ABI exists in `core/rust` but the Dart-side
/// binding is wired in Phase 3 once the Flutter/Rust bridge toolchain
/// is set up. Until then every operation fails loudly — the UI shows
/// the error state instead of pretending to connect.
class FfiVpnService implements VpnService {
  @override
  Stream<VpnEvent> get events => const Stream.empty();

  @override
  bool get isMock => false;

  @override
  Future<void> connect(NodeConfig node) =>
      throw UnsupportedError('Rust core bridge not linked yet (Phase 3)');

  @override
  Future<void> disconnect() async {}

  @override
  Future<int?> testLatency(NodeConfig node) async => null;

  @override
  void dispose() {}
}
