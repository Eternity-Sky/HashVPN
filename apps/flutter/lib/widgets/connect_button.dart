import 'package:flutter/material.dart';

import '../models/connection_state.dart';

/// The visual center of the app: one large circular button.
/// Colors convey state; a small spinner covers connecting/reconnecting.
class ConnectButton extends StatelessWidget {
  const ConnectButton({super.key, required this.state, required this.onTap});

  final ConnectionState state;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (Color bg, Color fg, IconData icon) = switch (state) {
      ConnectionState.connected => (
          const Color(0xFF16A34A),
          Colors.white,
          Icons.link_rounded,
        ),
      ConnectionState.connecting ||
      ConnectionState.reconnecting =>
        (scheme.surfaceContainerHighest, scheme.primary, Icons.sync_rounded),
      ConnectionState.disconnecting =>
        (scheme.surfaceContainerHighest, scheme.onSurfaceVariant, Icons.sync_rounded),
      ConnectionState.error => (const Color(0xFFDC2626), Colors.white, Icons.error_outline_rounded),
      ConnectionState.disconnected =>
        (scheme.surfaceContainerHighest, scheme.onSurface, Icons.power_settings_new_rounded),
    };

    final busy = state.isBusy || state == ConnectionState.disconnecting;

    return Semantics(
      button: true,
      label: 'Connect',
      child: InkWell(
        onTap: busy ? null : onTap,
        customBorder: const CircleBorder(),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 250),
          width: 208,
          height: 208,
          decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
          child: Center(
            child: busy
                ? SizedBox(
                    width: 56,
                    height: 56,
                    child: CircularProgressIndicator(
                      strokeWidth: 3,
                      color: fg,
                    ),
                  )
                : Icon(icon, size: 72, color: fg),
          ),
        ),
      ),
    );
  }
}
