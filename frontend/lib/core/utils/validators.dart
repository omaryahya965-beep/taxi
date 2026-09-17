import 'dart:math' as math;

import '../constants/app_strings.dart';

class Validators {
  Validators._();

  static String? email(String? value) {
    final v = value?.trim() ?? '';
    if (v.isEmpty || !v.contains('@') || !v.contains('.')) {
      return ErrorMessages.invalidEmail;
    }
    return null;
  }

  static String? password(String? value) {
    if ((value ?? '').length < 6) {
      return ErrorMessages.invalidPassword;
    }
    return null;
  }

  static String? name(String? value) {
    if ((value ?? '').trim().length < 2) {
      return ErrorMessages.nameRequired;
    }
    return null;
  }

  static bool isValidLatLng(double? lat, double? lng) {
    if (lat == null || lng == null) return false;
    if (lat.isNaN || lng.isNaN) return false;
    return lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180;
  }
}

class GeoUtils {
  GeoUtils._();

  static double distanceMeters({
    required double fromLat,
    required double fromLng,
    required double toLat,
    required double toLng,
  }) {
    const earth = 6371000.0;
    final dLat = _toRad(toLat - fromLat);
    final dLng = _toRad(toLng - fromLng);
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(_toRad(fromLat)) *
            math.cos(_toRad(toLat)) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
    return earth * c;
  }

  static String formatWaiting(DateTime createdAt, {DateTime? now}) {
    final t = now ?? DateTime.now().toUtc();
    final minutes = t.difference(createdAt.toUtc()).inMinutes;
    if (minutes < 1) return 'الآن';
    if (minutes < 60) return 'منذ $minutes د';
    final hours = minutes ~/ 60;
    return 'منذ $hours س';
  }

  static String formatDistance(double meters) {
    if (meters < 1000) {
      return '${meters.round()} م';
    }
    return '${(meters / 1000).toStringAsFixed(1)} كم';
  }

  static double _toRad(double deg) => deg * math.pi / 180;
}
