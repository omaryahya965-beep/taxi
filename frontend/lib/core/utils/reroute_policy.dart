import '../../models/lat_lng_point.dart';
import '../../models/pickup_route.dart';
import 'navigation_geo.dart';
import 'validators.dart';

enum RerouteReason { initial, offRoute, moved, stale }

/// Decides when a new pickup route is worth requesting. Routing is never
/// requested per GPS fix: only when the current route no longer describes the
/// trip, and never more often than [minInterval].
class ReroutePolicy {
  const ReroutePolicy({
    this.offRouteMeters = 60,
    this.movedMeters = 300,
    this.maxRouteAge = const Duration(seconds: 90),
    this.minMoveForStaleMeters = 25,
    this.minInterval = const Duration(seconds: 10),
  });

  /// Driver farther than this from the route polyline → reroute.
  final double offRouteMeters;

  /// Driver farther than this from the route's origin → reroute (refresh ETA).
  final double movedMeters;

  /// Route older than this → reroute, but only if the driver moved at all.
  final Duration maxRouteAge;
  final double minMoveForStaleMeters;

  /// Hard floor between routing requests (successful or failed).
  final Duration minInterval;

  RerouteReason? evaluate({
    required PickupRoute? route,
    required LatLngPoint position,
    required DateTime now,
    DateTime? lastAttemptAt,
  }) {
    if (lastAttemptAt != null && now.difference(lastAttemptAt) < minInterval) {
      return null;
    }
    if (route == null) return RerouteReason.initial;

    if (NavigationGeo.distanceToPolyline(position, route.points) > offRouteMeters) {
      return RerouteReason.offRoute;
    }
    final fromOrigin = GeoUtils.distanceMeters(
      fromLat: route.origin.latitude,
      fromLng: route.origin.longitude,
      toLat: position.latitude,
      toLng: position.longitude,
    );
    if (fromOrigin > movedMeters) return RerouteReason.moved;
    if (now.difference(route.receivedAt) > maxRouteAge && fromOrigin > minMoveForStaleMeters) {
      return RerouteReason.stale;
    }
    return null;
  }
}

/// Controlled backoff after routing failures: 5 s, 10 s, 20 s, 40 s, then 60 s.
Duration routingRetryDelay(int failures) {
  final seconds = 5 * (1 << (failures - 1).clamp(0, 4));
  return Duration(seconds: seconds > 60 ? 60 : seconds);
}
