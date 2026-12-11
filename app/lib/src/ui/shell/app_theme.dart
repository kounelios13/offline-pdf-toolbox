import 'package:flutter/material.dart';

/// Material 3 Light and Dark themes for Offline PDF Toolbox (ADR-007).
///
/// Enforces `>= 48dp` interactive touch targets, high-contrast focus outlines,
/// and dark scrim colors for thumbnail badges so badges remain legible in both
/// Light and Dark themes over bright PDF page thumbnails.
abstract final class AppTheme {
  static const double minTouchTarget = 48.0;

  /// Dark scrim (`>= 4.5:1` contrast against [lightOnScrim]) for thumbnail badges.
  static const Color darkScrim = Color(0xD9111318);
  static const Color lightOnScrim = Color(0xFFFFFFFF);

  static const Color _seedColor = Color(0xFF155E75);

  static ThemeData light() {
    final scheme = ColorScheme.fromSeed(
      seedColor: _seedColor,
      brightness: Brightness.light,
    ).copyWith(
      outline: const Color(0xFF475569),
    );
    return _buildTheme(scheme);
  }

  static ThemeData dark() {
    final scheme = ColorScheme.fromSeed(
      seedColor: _seedColor,
      brightness: Brightness.dark,
    ).copyWith(
      outline: const Color(0xFF94A3B8),
    );
    return _buildTheme(scheme);
  }

  static ThemeData _buildTheme(ColorScheme scheme) {
    const minButtonSize = WidgetStatePropertyAll<Size>(
      Size(minTouchTarget, minTouchTarget),
    );

    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      materialTapTargetSize: MaterialTapTargetSize.padded,
      visualDensity: VisualDensity.standard,
      filledButtonTheme: const FilledButtonThemeData(
        style: ButtonStyle(
          minimumSize: minButtonSize,
          padding: WidgetStatePropertyAll<EdgeInsetsGeometry>(
            EdgeInsetsDirectional.symmetric(horizontal: 20, vertical: 12),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: ButtonStyle(
          minimumSize: minButtonSize,
          side: WidgetStateProperty.resolveWith<BorderSide>((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(color: scheme.primary, width: 2.5);
            }
            return BorderSide(color: scheme.outline, width: 1.5);
          }),
        ),
      ),
      textButtonTheme: const TextButtonThemeData(
        style: ButtonStyle(minimumSize: minButtonSize),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          minimumSize: minButtonSize,
          tapTargetSize: MaterialTapTargetSize.padded,
          side: WidgetStateProperty.resolveWith<BorderSide?>((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(color: scheme.primary, width: 2.0);
            }
            return null;
          }),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        border: const OutlineInputBorder(),
        enabledBorder: OutlineInputBorder(
          borderSide: BorderSide(color: scheme.outline, width: 1.25),
        ),
        focusedBorder: OutlineInputBorder(
          borderSide: BorderSide(color: scheme.primary, width: 2.25),
        ),
      ),
      listTileTheme: const ListTileThemeData(
        minTileHeight: 56,
        contentPadding: EdgeInsetsDirectional.symmetric(
          horizontal: 16,
          vertical: 4,
        ),
      ),
      chipTheme: ChipThemeData(
        side: BorderSide(color: scheme.outline),
      ),
    );
  }
}
