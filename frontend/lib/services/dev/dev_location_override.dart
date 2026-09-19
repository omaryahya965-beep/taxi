import 'package:flutter/foundation.dart' show kDebugMode;

import '../../core/utils/dev_log.dart';
import '../../models/profile.dart';
import '../location_service.dart';

/// DEV/TEST ONLY -- manual multi-client dispatch testing.
///
/// Two driver browser sessions on the same physical machine (Chrome + Edge)
/// share one real GPS source, so they can never be told apart as separate
/// road positions. This makes a session report a fixed point instead, so the
/// whole real pipeline runs unmodified against it: map self-marker, shift
/// start location, GPS watch, heartbeat/API write, realtime broadcast,
/// PostGIS eligibility and OSRM ranking.
///
/// The point comes from a **compile-time dart-define, per `flutter run`**:
///
///     flutter run -d chrome --dart-define=DEV_DRIVER_LAT=31.907176 \
///                           --dart-define=DEV_DRIVER_LNG=35.201747
///
/// Deliberately *not* keyed off the authenticated account: doing that made
/// the override depend on auth state being present when
/// `locationServiceProvider` is first read, and on that provider being
/// rebuilt (and the already-running GPS subscription being torn down and
/// re-established) once login completed. A compile-time constant is fixed
/// before the first frame, so there is no ordering or rebuild question at
/// all -- which browser window it is decides which point it reports.
///
/// Safety: `kDebugMode` is false in any release build, so this is inert in
/// production no matter what is passed or left in source. With no dart-define
/// given, the real `LocationService` is returned untouched -- so the
/// passenger app, and every normal driver, keep real GPS behaviour exactly.
///
/// To remove after the manual test: delete this file, and the override block
/// in `locationServiceProvider` (auth_provider.dart).
const String _devLatRaw = String.fromEnvironment('DEV_DRIVER_LAT');
const String _devLngRaw = String.fromEnvironment('DEV_DRIVER_LNG');

/// The fixed point this build was launched with, or null for real GPS.
LatLngPoint? get devFixedDriverLocation {
  if (!kDebugMode) return null;
  final lat = double.tryParse(_devLatRaw);
  final lng = double.tryParse(_devLngRaw);
  if (lat == null || lng == null) return null;
  return LatLngPoint(lat, lng);
}

/// Proof, printed to the browser console at startup, of whether the override
/// is active and what it will report. The first line is deliberately in a
/// fixed, greppable shape -- `[DEV-GPS] ACTIVE lat=... lng=...` or
/// `[DEV-GPS] INACTIVE (real GPS)` -- so comparing two dev sessions (e.g. one
/// Chrome window per test driver) side by side never needs more than
/// skimming each console for that one line.
void logDevLocationOverrideStatus({String? driverEmail}) {
  final point = devFixedDriverLocation;
  devLog(
    point == null
        ? '[DEV-GPS] INACTIVE (real GPS)'
        : '[DEV-GPS] ACTIVE lat=${point.latitude} lng=${point.longitude}',
  );
  devLog(
    '[DEV-GPS] kDebugMode=$kDebugMode '
    'DEV_DRIVER_LAT="$_devLatRaw" DEV_DRIVER_LNG="$_devLngRaw" '
    'driverEmail=${driverEmail ?? "<none yet>"} '
    'service=${point == null ? "LocationService" : "DevOverrideLocationService"}',
  );
}

/// Reports a fixed point instead of the browser's real geolocation, for both
/// the one-shot read (`getCurrent`, used when going on shift) and the live
/// stream (`watch`, which drives the self-marker and the location heartbeat).
///
/// `Geolocator` is never called while this is in use, so no real browser
/// position can enter the pipeline behind it.
class DevOverrideLocationService extends LocationService {
  DevOverrideLocationService(this.fixedPoint);

  final LatLngPoint fixedPoint;

  @override
  Future<bool> isServiceEnabled() async => true;

  @override
  Future<LocationPermissionUi> checkPermission() async => LocationPermissionUi.granted;

  @override
  Future<LocationPermissionUi> requestPermission() async => LocationPermissionUi.granted;

  @override
  Future<LatLngPoint?> getLastKnownFresh() async => fixedPoint;

  @override
  Future<LatLngPoint> getCurrent() async {
    devLog('[DEV-GPS] getCurrent() -> ${fixedPoint.latitude}, ${fixedPoint.longitude}');
    return fixedPoint;
  }

  @override
  Stream<LatLngPoint> watch({int intervalSeconds = 5, double distanceFilter = 0}) {
    devLog('[DEV-GPS] watch() started -> ${fixedPoint.latitude}, ${fixedPoint.longitude}');
    final period = Duration(seconds: intervalSeconds < 1 ? 5 : intervalSeconds);
    // Emit immediately, then keep repeating: the first fix must not wait a
    // whole interval, or the shift can start before any point is reported.
    return Stream<LatLngPoint>.multi((controller) {
      controller.add(fixedPoint);
      final timer = Stream<void>.periodic(period).listen((_) {
        controller.add(fixedPoint);
      });
      controller.onCancel = timer.cancel;
    });
  }

  @override
  Future<void> stop() async {}
}
