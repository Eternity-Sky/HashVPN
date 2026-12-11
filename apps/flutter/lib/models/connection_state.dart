/// Mirrors `hashvpn_core::state::ConnectionState` (snake_case JSON).
enum ConnectionState {
  disconnected,
  connecting,
  connected,
  disconnecting,
  reconnecting,
  error;

  static ConnectionState fromJson(String? s) => switch (s) {
        'connecting' => ConnectionState.connecting,
        'connected' => ConnectionState.connected,
        'disconnecting' => ConnectionState.disconnecting,
        'reconnecting' => ConnectionState.reconnecting,
        'error' => ConnectionState.error,
        _ => ConnectionState.disconnected,
      };

  String get label => switch (this) {
        ConnectionState.disconnected => 'Disconnected',
        ConnectionState.connecting => 'Connecting',
        ConnectionState.connected => 'Connected',
        ConnectionState.disconnecting => 'Disconnecting',
        ConnectionState.reconnecting => 'Reconnecting',
        ConnectionState.error => 'Error',
      };

  bool get isBusy =>
      this == ConnectionState.connecting ||
      this == ConnectionState.disconnecting ||
      this == ConnectionState.reconnecting;
}
