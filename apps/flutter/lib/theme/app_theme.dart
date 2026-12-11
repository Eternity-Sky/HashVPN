import 'package:flutter/material.dart';

/// HashVPN theme: professional network-tool look.
/// Deep neutral dark theme by default; clean light theme optional.
/// No gradients, no glow effects, no decorative cards.
class AppTheme {
  static const Color accent = Color(0xFF3B82F6);

  static ThemeData dark() {
    final base = ThemeData(brightness: Brightness.dark, useMaterial3: true);
    return base.copyWith(
      scaffoldBackgroundColor: const Color(0xFF0B0D10),
      colorScheme: const ColorScheme.dark(
        primary: accent,
        surface: Color(0xFF14171C),
        surfaceContainerHighest: Color(0xFF1C2129),
        onSurface: Color(0xFFE6E9EF),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFF0B0D10),
        elevation: 0,
        centerTitle: false,
      ),
      dividerTheme: const DividerThemeData(
        color: Color(0xFF232932),
        thickness: 1,
      ),
      snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
    );
  }

  static ThemeData light() {
    final base = ThemeData(brightness: Brightness.light, useMaterial3: true);
    return base.copyWith(
      scaffoldBackgroundColor: const Color(0xFFF7F8FA),
      colorScheme: const ColorScheme.light(
        primary: accent,
        surface: Colors.white,
        surfaceContainerHighest: Color(0xFFEEF1F5),
        onSurface: Color(0xFF1B1F27),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFFF7F8FA),
        elevation: 0,
        centerTitle: false,
      ),
      dividerTheme: const DividerThemeData(
        color: Color(0xFFE2E6EC),
        thickness: 1,
      ),
    );
  }
}
