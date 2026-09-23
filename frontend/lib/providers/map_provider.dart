import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme/app_colors.dart';
import '../core/utils/validators.dart';
import '../models/enums.dart';
import '../services/dev/synthetic_markers.dart';
import '../services/map/map_models.dart';
import 'driver_provider.dart';
import 'passenger_provider.dart';
import 'service_provider.dart';

/// Distance under which the live GPS dot is hidden behind the pickup marker,
/// so a passenger standing at their pickup point sees a single marker.
const double _duplicateMarkerMeters = 15.0;

final passengerMarkersProvider = Provider<MarkerList>((ref) {
  final session = ref.watch(passengerControllerProvider);
  final markers = <MapMarkerData>[];
  // The self-location marker must only ever reflect a real, fresh GPS fix --
  // never `mapOrigin`, which deliberately falls back to the service's center
  // when GPS isn't known yet (that fallback exists only for camera framing
  // and the "nearby drivers" radius, not for a marker claiming "this is
  // you"). Showing a marker at the service center before the first fix
  // arrives, then jumping it to the real position, is exactly the fake-
  // location bug this avoids -- see docs/MAPS_AND_GEO.md "Mobile startup".
  final loc = session.userLocation;
  final req = session.myRequest;
  final pickup = session.pickupSelection;

  final userMarker = loc == null
      ? null
      : MapMarkerData(
          id: 'user',
          position: MapLatLng(loc.latitude, loc.longitude),
          kind: MapMarkerKind.user,
          title: AppStringsLocal.currentLocation,
        );

  if (pickup != null) {
    // Choosing/confirming a pickup point: the movable marker represents the
    // future confirmed location, kept visually distinct from (and, when
    // essentially co-located, in front of) the live GPS dot.
    final dist = loc == null
        ? double.infinity
        : GeoUtils.distanceMeters(
            fromLat: loc.latitude,
            fromLng: loc.longitude,
            toLat: pickup.selected.latitude,
            toLng: pickup.selected.longitude,
          );
    if (userMarker != null && dist >= _duplicateMarkerMeters) markers.add(userMarker);
    markers.add(
      MapMarkerData(
        id: kPickupSelectionMarkerId,
        position: MapLatLng(pickup.selected.latitude, pickup.selected.longitude),
        kind: MapMarkerKind.pickupSelection,
        title: AppStringsLocal.pickupSelection,
      ),
    );
  } else if (req != null && req.isActive && req.hasLocation) {
    // The passenger's own request always carries their own exact point (this
    // is their own submitted location, never subject to the driver-only
    // visibility gate); the null check is defensive only.
    final dist = loc == null
        ? double.infinity
        : GeoUtils.distanceMeters(
            fromLat: loc.latitude,
            fromLng: loc.longitude,
            toLat: req.latitude!,
            toLng: req.longitude!,
          );
    if (userMarker != null && dist >= _duplicateMarkerMeters) markers.add(userMarker);
    // Exact confirmed pickup point (may differ from raw GPS -- the
    // passenger's manually chosen "meet me here" location).
    markers.add(
      MapMarkerData(
        id: req.id,
        position: MapLatLng(req.latitude!, req.longitude!),
        kind: MapMarkerKind.passenger,
        title: AppStringsLocal.waitingPassenger,
      ),
    );
  } else if (userMarker != null) {
    markers.add(userMarker);
  }
  // The driver who declared "أنا جاي" for this passenger is drawn distinctly.
  final comingDriverId = req != null && req.isActive ? req.approachingDriverId : null;
  for (final d in session.nearbyDrivers) {
    if (d.latitude == null || d.longitude == null) continue;
    markers.add(
      MapMarkerData(
        id: d.id,
        position: MapLatLng(d.latitude!, d.longitude!),
        kind: MapMarkerKind.driver,
        title: d.vehicleNumber,
        status: d.status.value,
        subtitle: '${d.availableSeats}',
        heading: d.heading,
        badge: d.id == comingDriverId ? MarkerBadge.coming : null,
      ),
    );
  }
  // DEV/PROFILE ONLY (compile-time define; folds away otherwise).
  if (syntheticMarkersEnabled) markers.addAll(ref.watch(syntheticMarkersProvider));
  return MarkerList(markers);
});

final driverMarkersProvider = Provider<MarkerList>((ref) {
  final session = ref.watch(driverControllerProvider);
  // Endpoint names come from the selected line itself, so a passenger marker
  // on any line reads correctly without this file knowing any line's name.
  final service = ref.watch(selectedServiceProvider);
  final markers = <MapMarkerData>[];
  final me = session.driver;
  final gps = session.liveGps;
  final lat = gps?.latitude ?? me?.latitude;
  final lng = gps?.longitude ?? me?.longitude;
  if (lat != null && lng != null && me != null) {
    markers.add(
      MapMarkerData(
        id: 'me',
        position: MapLatLng(lat, lng),
        kind: MapMarkerKind.driverSelf,
        title: me.vehicleNumber,
        status: me.status.value,
        heading: session.heading,
      ),
    );
  }
  // Every active passenger in this driver's partition shows a marker; there
  // is no assignment/ownership concept in the presence-only product.
  for (final r in session.waiting) {
    if (!r.hasLocation) continue;
    final approaching = r.approachingDriverId;
    final badge = approaching == null
        ? null
        : (approaching == me?.id ? MarkerBadge.mine : MarkerBadge.claimed);
    final toName = service?.displayToAreaAr ?? '';
    final fromName = service?.fromAreaAr ?? '';
    final dirText = r.direction == Direction.aToB
        ? (toName.isEmpty ? '' : 'إلى $toName')
        : (r.direction == Direction.bToA
            ? (fromName.isEmpty ? '' : 'إلى $fromName')
            : '');
    markers.add(
      MapMarkerData(
        id: r.id,
        position: MapLatLng(r.latitude!, r.longitude!),
        kind: MapMarkerKind.passengerWaiting,
        title: AppStringsLocal.waitingPassenger,
        subtitle: dirText.isNotEmpty ? dirText : null,
        badge: badge,
      ),
    );
  }
  // DEV/PROFILE ONLY (compile-time define; folds away otherwise).
  if (syntheticMarkersEnabled) markers.addAll(ref.watch(syntheticMarkersProvider));
  return MarkerList(markers);
});

class AppStringsLocal {
  static const currentLocation = 'الموقع الحالي';
  static const waitingPassenger = 'راكب ينتظر';
  static const pickupSelection = 'مكان الالتقاء';
}

Color statusColor(DriverStatus status) {
  switch (status) {
    case DriverStatus.available:
      return AppColors.available;
    case DriverStatus.almostFull:
      return AppColors.almostFull;
    case DriverStatus.full:
      return AppColors.full;
    case DriverStatus.offline:
      return AppColors.offline;
  }
}

String statusLabel(DriverStatus status) {
  switch (status) {
    case DriverStatus.available:
      return 'متاح';
    case DriverStatus.almostFull:
      return 'شبه ممتلئ';
    case DriverStatus.full:
      return 'ممتلئ';
    case DriverStatus.offline:
      return 'غير متصل';
  }
}
