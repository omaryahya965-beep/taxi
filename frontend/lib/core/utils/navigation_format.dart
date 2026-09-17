/// Arabic distance / ETA wording for pickup navigation.
class NavigationFormat {
  NavigationFormat._();

  static String distance(double meters) {
    if (meters < 1000) {
      final rounded = (meters / 10).round() * 10;
      return '${rounded < 10 ? 10 : rounded} م';
    }
    return '${(meters / 1000).toStringAsFixed(1)} كم';
  }

  static String eta(double seconds) {
    if (seconds < 60) return 'أقل من دقيقة';
    final minutes = (seconds / 60).round();
    if (minutes == 1) return 'حوالي دقيقة';
    if (minutes == 2) return 'حوالي دقيقتين';
    if (minutes <= 10) return 'حوالي $minutes دقائق';
    return 'حوالي $minutes دقيقة';
  }
}
