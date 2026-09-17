import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/profile.dart';
import '../services/map/map_models.dart';
import 'driver_provider.dart';
import 'passenger_eta_provider.dart';
import 'pickup_navigation_provider.dart';

/// Converted point lists per route object, so the map's line cache sees the
/// same list instance until the route actually changes.
final Expando<List<MapLatLng>> _routePoints = Expando('pickupRoutePoints');

List<MapLatLng> pickupRoutePoints(PickupRoute route) =>
    _routePoints[route] ??= List.unmodifiable([for (final p in route.points) MapLatLng(p.latitude, p.longitude)]);

/// Driver map overlays: strong pickup route, or a dashed straight hint to the
/// passenger while no road route is available. Empty outside navigation.
final driverPickupLinesProvider = Provider<List<MapLine>>((ref) {
  final nav = ref.watch(pickupNavigationProvider);
  final target = nav.target;
  if (target == null) return const [];
  final route = nav.route;
  if (route != null) {
    return [MapLine(id: 'pickup-route', points: pickupRoutePoints(route), style: MapLineStyle.pickupNavigation)];
  }
  final gps = ref.watch(driverControllerProvider.select((s) => s.liveGps));
  if (!nav.routingFailed || gps == null) return const [];
  return [
    MapLine(
      id: 'pickup-fallback',
      points: [
        MapLatLng(gps.latitude, gps.longitude),
        MapLatLng(target.destination.latitude, target.destination.longitude),
      ],
      style: MapLineStyle.pickupFallback,
    ),
  ];
});

/// Passenger map overlay: light preview of the driver's way in.
final passengerPickupLinesProvider = Provider<List<MapLine>>((ref) {
  final route = ref.watch(passengerEtaProvider.select((s) => s.route));
  if (route == null) return const [];
  return [MapLine(id: 'pickup-preview', points: pickupRoutePoints(route), style: MapLineStyle.pickupPreview)];
});
