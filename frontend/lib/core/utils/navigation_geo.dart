import 'dart:math' as math;

import '../../models/lat_lng_point.dart';
import 'validators.dart';

/// Small geometry helpers for pickup navigation (local metric approximations,
/// accurate to well under a metre at city scale).
class NavigationGeo {
  NavigationGeo._();

  static const _earthRadius = 6371000.0;

  /// Shortest distance in metres from [p] to the polyline [line].
  static double distanceToPolyline(LatLngPoint p, List<LatLngPoint> line) {
    if (line.isEmpty) return double.infinity;
    if (line.length == 1) {
      return GeoUtils.distanceMeters(
          fromLat: p.latitude, fromLng: p.longitude, toLat: line.first.latitude, toLng: line.first.longitude);
    }
    // Project around p: x east, y north, in metres.
    final cosLat = math.cos(p.latitude * math.pi / 180);
    double x(LatLngPoint q) => (q.longitude - p.longitude) * math.pi / 180 * _earthRadius * cosLat;
    double y(LatLngPoint q) => (q.latitude - p.latitude) * math.pi / 180 * _earthRadius;

    var best = double.infinity;
    for (var i = 0; i < line.length - 1; i++) {
      final ax = x(line[i]), ay = y(line[i]);
      final bx = x(line[i + 1]), by = y(line[i + 1]);
      final dx = bx - ax, dy = by - ay;
      final lengthSq = dx * dx + dy * dy;
      var t = lengthSq == 0 ? 0.0 : -(ax * dx + ay * dy) / lengthSq;
      t = t.clamp(0.0, 1.0);
      final cx = ax + t * dx, cy = ay + t * dy;
      final d = math.sqrt(cx * cx + cy * cy);
      if (d < best) best = d;
    }
    return best;
  }

  /// Initial bearing from [from] to [to], degrees clockwise from north.
  static double bearing(LatLngPoint from, LatLngPoint to) {
    final lat1 = from.latitude * math.pi / 180;
    final lat2 = to.latitude * math.pi / 180;
    final dLng = (to.longitude - from.longitude) * math.pi / 180;
    final y = math.sin(dLng) * math.cos(lat2);
    final x = math.cos(lat1) * math.sin(lat2) - math.sin(lat1) * math.cos(lat2) * math.cos(dLng);
    return (math.atan2(y, x) * 180 / math.pi + 360) % 360;
  }
}
