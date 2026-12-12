/// Mirrors `hashvpn_core::state::ConnectionState` (snake_case JSON).
/// Named `VpnState` in Dart to avoid clashing with Flutter's own
/// `ConnectionState` (widgets/async).
enum VpnState {
  disconnected,
  requestingPermission,
  connecting,
  connected,
  disconnecting,
  reconnecting,
  error;

  static VpnState fromJson(String? s) => switch (s) {
        'requesting_permission' => VpnState.requestingPermission,
        'connecting' => VpnState.connecting,
        'connected' => VpnState.connected,
        'disconnecting' => VpnState.disconnecting,
        'reconnecting' => VpnState.reconnecting,
        'error' => VpnState.error,
        _ => VpnState.disconnected,
      };

  String get label => switch (this) {
        VpnState.disconnected => '未连接',
        VpnState.requestingPermission => '授权中',
        VpnState.connecting => '连接中',
        VpnState.connected => '已连接',
        VpnState.disconnecting => '断开中',
        VpnState.reconnecting => '重连中',
        VpnState.error => '错误',
      };

  bool get isBusy =>
      this == VpnState.requestingPermission ||
      this == VpnState.connecting ||
      this == VpnState.disconnecting ||
      this == VpnState.reconnecting;
}
