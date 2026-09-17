import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme/app_colors.dart';
import '../core/utils/validators.dart';
import '../models/enums.dart';
import '../services/map/map_models.dart';
import 'driver_provider.dart';
import 'passenger_provider.dart';

/// Distance under which the live GPS dot is hidden behind the pickup marker,
/// so a passenger standing at their pickup point sees a single marker.
const double _duplicateMarkerMeters = 15.0;

final passengerMarkersProvider = Provider<MarkerList>((ref) {
  final session = ref.watch(passengerControllerProvider);
  final markers = <MapMarkerData>[];
  final loc = session.mapOrigin;
  final req = session.myRequest;

  final userMarker = loc == null
      ? null
      : MapMarkerData(
          id: 'user',
          position: MapLatLng(loc.latitude, loc.longitude),
          kind: MapMarkerKind.user,
          title: AppStringsLocal.currentLocation,
        );

  if (req != null && req.isActive) {
    final dist = loc == null
        ? double.infinity
        : GeoUtils.distanceMeters(
            fromLat: loc.latitude,
            fromLng: loc.longitude,
            toLat: req.latitude,
            toLng: req.longitude,
          );
    if (userMarker != null && dist >= _duplicateMarkerMeters) markers.add(userMarker);
    // Exact submitted pickup point.
    markers.add(
      MapMarkerData(
        id: req.id,
        position: MapLatLng(req.latitude, req.longitude),
        kind: MapMarkerKind.passenger,
        title: AppStringsLocal.waitingPassenger,
      ),
    );
  } else if (userMarker != null) {
    markers.add(userMarker);
  }
  final comingDriver = session.isAcknowledged ? req!.acknowledgedBy : null;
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
        highlighted: d.id == comingDriver,
      ),
    );
  }
  return MarkerList(markers);
});

final driverMarkersProvider = Provider<MarkerList>((ref) {
  final session = ref.watch(driverControllerProvider);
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
  // Same collection that drives the waiting count.
  for (final r in session.waiting) {
    final dirText = r.direction == Direction.aToB
        ? 'إلى الطيرة'
        : (r.direction == Direction.bToA ? 'إلى رام الله' : '');
    markers.add(
      MapMarkerData(
        id: r.id,
        position: MapLatLng(r.latitude, r.longitude),
        kind: MapMarkerKind.passengerWaiting,
        title: AppStringsLocal.waitingPassenger,
        subtitle: dirText.isNotEmpty ? dirText : null,
      ),
    );
  }
  for (final r in session.acknowledged) {
    final mine = r.acknowledgedBy == me?.id;
    markers.add(
      MapMarkerData(
        id: r.id,
        position: MapLatLng(r.latitude, r.longitude),
        kind: MapMarkerKind.passengerAcknowledged,
        title: mine ? 'راكب قيد الوصول' : 'مقبول من سائق آخر',
        acknowledgedByMe: mine,
      ),
    );
  }
  return MarkerList(markers);
});

class AppStringsLocal {
  static const currentLocation = 'الموقع الحالي';
  static const waitingPassenger = 'راكب ينتظر';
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
