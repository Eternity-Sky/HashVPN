/// Mirrors `hashvpn_core::state::ConnectionState` (snake_case JSON).
/// Named `VpnState` in Dart to avoid clashing with Flutter's own
/// `ConnectionState` (widgets/async).
enum VpnState {
  disconnected,
  connecting,
  connected,
  disconnecting,
  reconnecting,
  error;

  static VpnState fromJson(String? s) => switch (s) {
        'connecting' => VpnState.connecting,
        'connected' => VpnState.connected,
        'disconnecting' => VpnState.disconnecting,
        'reconnecting' => VpnState.reconnecting,
        'error' => VpnState.error,
        _ => VpnState.disconnected,
      };

  String get label => switch (this) {
        VpnState.disconnected => 'Disconnected',
        VpnState.connecting => 'Connecting',
        VpnState.connected => 'Connected',
        VpnState.disconnecting => 'Disconnecting',
        VpnState.reconnecting => 'Reconnecting',
        VpnState.error => 'Error',
      };

  bool get isBusy =>
      this == VpnState.connecting ||
      this == VpnState.disconnecting ||
      this == VpnState.reconnecting;
}
