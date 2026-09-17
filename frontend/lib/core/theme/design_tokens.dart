import 'package:flutter/material.dart';

/// Unified design tokens for the transit application (رام الله ↔ خربة الطيرة).
/// Optimized for sunlight legibility, high contrast, responsive desktop/mobile,
/// and smooth, polished micro-interactions.
class AppDesignTokens {
  AppDesignTokens._();

  // Spacing
  static const double space2 = 2.0;
  static const double space4 = 4.0;
  static const double space6 = 6.0;
  static const double space8 = 8.0;
  static const double space12 = 12.0;
  static const double space16 = 16.0;
  static const double space20 = 20.0;
  static const double space24 = 24.0;
  static const double space32 = 32.0;
  static const double space40 = 40.0;

  // Corner Radii
  static const double radius8 = 8.0;
  static const double radius12 = 12.0;
  static const double radius16 = 16.0;
  static const double radius20 = 20.0;
  static const double radius24 = 24.0;
  static const double radius28 = 28.0;
  static const double radiusFull = 999.0;

  static final BorderRadius br8 = BorderRadius.circular(radius8);
  static final BorderRadius br12 = BorderRadius.circular(radius12);
  static final BorderRadius br16 = BorderRadius.circular(radius16);
  static final BorderRadius br20 = BorderRadius.circular(radius20);
  static final BorderRadius br24 = BorderRadius.circular(radius24);
  static final BorderRadius br28 = BorderRadius.circular(radius28);
  static final BorderRadius brFull = BorderRadius.circular(radiusFull);

  // Button & Touch Target Heights
  static const double minTouchTarget = 48.0;
  static const double primaryCtaHeight = 56.0;
  static const double secondaryButtonHeight = 48.0;
  static const double compactButtonHeight = 40.0;

  // Desktop / Tablet Responsive Constraint
  static const double maxCardWidth = 480.0;

  // Primary Transit Theme Colors (Emerald / Teal + Deep Navy)
  static const Color primaryTeal = Color(0xFF0D9488);
  static const Color primaryTealDark = Color(0xFF0F766E);
  static const Color primaryAccent = Color(0xFF059669);
  static const Color primaryBlue = Color(0xFF1E40AF);
  static const Color primaryLight = Color(0xFFF0FDF4);
  static const Color primaryBgLight = Color(0xFFF8FAFC);

  // Semantic Operational States
  static const Color waiting = Color(0xFFD97706);
  static const Color waitingBg = Color(0xFFFEF3C7);
  static const Color acknowledged = Color(0xFF059669);
  static const Color acknowledgedBg = Color(0xFFD1FAE5);
  static const Color pickedUp = Color(0xFF10B981);
  static const Color pickedUpBg = Color(0xFFECFDF5);
  static const Color offline = Color(0xFF64748B);
  static const Color offlineBg = Color(0xFFF1F5F9);
  static const Color error = Color(0xFFDC2626);
  static const Color errorBg = Color(0xFFFEE2E2);

  // Surfaces & Text (High contrast for sunlight)
  static const Color surface = Color(0xFFFFFFFF);
  static const Color surfaceMuted = Color(0xFFF8FAFC);
  static const Color border = Color(0xFFE2E8F0);
  static const Color borderSubtle = Color(0xFFCBD5E1);
  static const Color textPrimary = Color(0xFF0F172A);
  static const Color textSecondary = Color(0xFF334155);
  static const Color textMuted = Color(0xFF64748B);

  // Gradients
  static const LinearGradient primaryGradient = LinearGradient(
    colors: [Color(0xFF0F766E), Color(0xFF059669)],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  static const LinearGradient heroGradient = LinearGradient(
    colors: [Color(0xFF042F2E), Color(0xFF0F766E), Color(0xFF115E59)],
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
  );

  static const LinearGradient cardSurfaceGradient = LinearGradient(
    colors: [Color(0xFFFFFFFF), Color(0xFFF8FAFC)],
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
  );

  // Shadows: Clean, solid, multi-layered
  static const List<BoxShadow> cardShadow = [
    BoxShadow(
      color: Color(0x140F172A),
      blurRadius: 16,
      offset: Offset(0, 4),
    ),
    BoxShadow(
      color: Color(0x0A0F172A),
      blurRadius: 4,
      offset: Offset(0, 1),
    ),
  ];

  static const List<BoxShadow> floatingShadow = [
    BoxShadow(
      color: Color(0x1F0F172A),
      blurRadius: 24,
      offset: Offset(0, 8),
    ),
    BoxShadow(
      color: Color(0x0A0F172A),
      blurRadius: 8,
      offset: Offset(0, 2),
    ),
  ];

  static const List<BoxShadow> ctaGlowShadow = [
    BoxShadow(
      color: Color(0x40059669),
      blurRadius: 16,
      offset: Offset(0, 6),
    ),
  ];

  // Card Decoration Helper
  static BoxDecoration cardDecoration({
    Color color = surface,
    BorderRadius? borderRadius,
    Border? customBorder,
    List<BoxShadow>? shadows,
  }) {
    return BoxDecoration(
      color: color,
      borderRadius: borderRadius ?? br20,
      border: customBorder ?? Border.all(color: border, width: 1.0),
      boxShadow: shadows ?? cardShadow,
    );
  }
}
