import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/utils/navigation_format.dart';
import 'package:service_map/core/utils/navigation_geo.dart';
import 'package:service_map/core/utils/reroute_policy.dart';
import 'package:service_map/models/profile.dart';

PickupRoute route({DateTime? receivedAt}) {
  final t = receivedAt ?? DateTime(2026, 1, 1, 12);
  // Straight east-west road along lat 31.905 (≈1.3 km).
  return PickupRoute(
    requestId: 'r1',
    points: const [LatLngPoint(31.905, 35.190), LatLngPoint(31.905, 35.204)],
    distanceM: 1300,
    durationS: 240,
    origin: const LatLngPoint(31.905, 35.190),
    destination: const LatLngPoint(31.905, 35.204),
    generatedAt: t,
    receivedAt: t,
  );
}

void main() {
  const policy = ReroutePolicy();
  final t0 = DateTime(2026, 1, 1, 12);

  group('ReroutePolicy', () {
    test('first route is requested immediately', () {
      expect(policy.evaluate(route: null, position: const LatLngPoint(31.905, 35.19), now: t0), RerouteReason.initial);
    });

    test('never requests faster than the minimum interval', () {
      expect(
        policy.evaluate(
          route: null,
          position: const LatLngPoint(31.905, 35.19),
          now: t0.add(const Duration(seconds: 5)),
          lastAttemptAt: t0,
        ),
        isNull,
      );
    });

    test('small movement along the route does not reroute', () {
      // ~95 m east, on the road
      expect(
        policy.evaluate(route: route(), position: const LatLngPoint(31.905, 35.191), now: t0.add(const Duration(seconds: 30)), lastAttemptAt: t0),
        isNull,
      );
    });

    test('deviation beyond the off-route threshold reroutes', () {
      // ~100 m north of the road
      expect(
        policy.evaluate(route: route(), position: const LatLngPoint(31.9059, 35.195), now: t0.add(const Duration(seconds: 30)), lastAttemptAt: t0),
        RerouteReason.offRoute,
      );
    });

    test('driving far along the route refreshes the route/ETA', () {
      // ~380 m east of the origin, still on the road
      expect(
        policy.evaluate(route: route(), position: const LatLngPoint(31.905, 35.194), now: t0.add(const Duration(seconds: 30)), lastAttemptAt: t0),
        RerouteReason.moved,
      );
    });

    test('old route reroutes only if the driver actually moved', () {
      final later = t0.add(const Duration(seconds: 120));
      expect(
        policy.evaluate(route: route(), position: const LatLngPoint(31.905, 35.1901), now: later, lastAttemptAt: t0),
        isNull,
      );
      expect(
        policy.evaluate(route: route(), position: const LatLngPoint(31.905, 35.1905), now: later, lastAttemptAt: t0),
        RerouteReason.stale,
      );
    });

    test('failure backoff grows and is capped at 60 s', () {
      expect([for (var i = 1; i <= 7; i++) routingRetryDelay(i).inSeconds], [5, 10, 20, 40, 60, 60, 60]);
    });
  });

  group('NavigationGeo', () {
    test('distance to polyline is perpendicular distance in metres', () {
      final d = NavigationGeo.distanceToPolyline(const LatLngPoint(31.9059, 35.197), route().points);
      expect(d, closeTo(100, 2));
    });

    test('bearing is clockwise from north', () {
      expect(NavigationGeo.bearing(const LatLngPoint(31.9, 35.2), const LatLngPoint(31.91, 35.2)), closeTo(0, 0.5));
      expect(NavigationGeo.bearing(const LatLngPoint(31.9, 35.2), const LatLngPoint(31.9, 35.21)), closeTo(90, 0.5));
    });
  });

  group('NavigationFormat', () {
    test('Arabic distance and ETA', () {
      expect(NavigationFormat.distance(1234), '1.2 كم');
      expect(NavigationFormat.distance(347), '350 م');
      expect(NavigationFormat.eta(245), 'حوالي 4 دقائق');
      expect(NavigationFormat.eta(30), 'أقل من دقيقة');
      expect(NavigationFormat.eta(120), 'حوالي دقيقتين');
    });
  });
}
