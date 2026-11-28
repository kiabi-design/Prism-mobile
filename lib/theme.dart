import 'dart:ui';

import 'package:flutter/material.dart';

const List<Color> accentColors = [
  Color(0xFF5B8CFF),
  Color(0xFF9B6BFF),
  Color(0xFFFF6B9D),
  Color(0xFFFF9F43),
  Color(0xFF2ED47A),
  Color(0xFF2EC4D6),
];

const List<String> accentNames = [
  'Синий',
  'Фиолетовый',
  'Розовый',
  'Оранжевый',
  'Зелёный',
  'Бирюзовый',
];

ThemeData buildTheme(Brightness brightness, Color accent) {
  final isDark = brightness == Brightness.dark;
  final scheme = ColorScheme.fromSeed(seedColor: accent, brightness: brightness);
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor:
        isDark ? const Color(0xFF0E1116) : const Color(0xFFF2F4F8),
    appBarTheme: AppBarTheme(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
    ),
  );
}

/// Фон в стиле liquid glass: тёмная или светлая основа и два цветных пятна акцента.
class AppBackground extends StatelessWidget {
  const AppBackground({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accent = theme.colorScheme.primary;
    final base = isDark ? const Color(0xFF0E1116) : const Color(0xFFF2F4F8);

    return Stack(
      children: [
        Positioned.fill(child: ColoredBox(color: base)),
        Positioned(
          top: -140,
          left: -100,
          child: _blob(accent, 340, isDark ? 0.35 : 0.22),
        ),
        Positioned(
          bottom: -160,
          right: -120,
          child: _blob(accent, 380, isDark ? 0.22 : 0.14),
        ),
        Positioned.fill(child: child),
      ],
    );
  }

  Widget _blob(Color c, double size, double opacity) {
    return IgnorePointer(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(
            colors: [c.withOpacity(opacity), c.withOpacity(0)],
          ),
        ),
      ),
    );
  }
}

/// Стеклянная карточка: размытие фона, полупрозрачная заливка и тонкая рамка.
class Glass extends StatelessWidget {
  const Glass({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.radius = 22,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final borderRadius = BorderRadius.circular(radius);
    return ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            borderRadius: borderRadius,
            color: isDark
                ? Colors.white.withOpacity(0.07)
                : Colors.white.withOpacity(0.6),
            border: Border.all(
              color: isDark
                  ? Colors.white.withOpacity(0.14)
                  : Colors.white.withOpacity(0.9),
            ),
          ),
          child: child,
        ),
      ),
    );
  }
}