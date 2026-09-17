import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../core/constants/app_strings.dart';
import '../core/errors/app_exception.dart';
import '../core/utils/validators.dart';
import '../models/profile.dart';

enum LocationPermissionUi { unknown, granted, denied, deniedForever, serviceOff }

class LocationService {
  StreamSubscription<Position>? _sub;
  StreamController<LatLngPoint>? _controller;
  double? lastAccuracyMeters;

  /// Device-reported direction of travel (degrees from north) of the latest
  /// fix, or null when unavailable / not moving (web, stationary).
  double? lastHeading;

  static const _minSpeedForHeading = 1.0; // m/s

  void _rememberHeading(Position p) {
    final valid = p.heading.isFinite && p.heading >= 0 && p.speed.isFinite && p.speed >= _minSpeedForHeading;
    lastHeading = valid ? p.heading % 360 : null;
  }

  bool get isAccuracyPoor => (lastAccuracyMeters ?? 0) > 100.0;
  String get accuracyWarning =>
      'دقة الـ GPS منخفضة (${lastAccuracyMeters?.round()}م). يُفضّل الانتقال لمكان مكشوف.';

  static const _quickTimeout = Duration(seconds: 4);
  static const _permissionTimeout = Duration(seconds: 12);
  static const _fixTimeout = Duration(seconds: 10);
  static const _maxLastKnownAge = Duration(minutes: 2);

  Future<bool> isServiceEnabled() async {
    try {
      return await Geolocator.isLocationServiceEnabled()
          .timeout(_quickTimeout, onTimeout: () => false);
    } catch (_) {
      return false;
    }
  }

  Future<LocationPermissionUi> checkPermission() async {
    try {
      final enabled = await isServiceEnabled();
      if (!enabled) return LocationPermissionUi.serviceOff;
      final p = await Geolocator.checkPermission()
          .timeout(_quickTimeout, onTimeout: () => LocationPermission.denied);
      return _map(p);
    } catch (_) {
      return LocationPermissionUi.denied;
    }
  }

  Future<LocationPermissionUi> requestPermission() async {
    try {
      final enabled = await isServiceEnabled();
      if (!enabled) return LocationPermissionUi.serviceOff;
      final current = await Geolocator.checkPermission()
          .timeout(_quickTimeout, onTimeout: () => LocationPermission.denied);
      if (current == LocationPermission.always ||
          current == LocationPermission.whileInUse) {
        return LocationPermissionUi.granted;
      }
      if (current == LocationPermission.deniedForever) {
        return LocationPermissionUi.deniedForever;
      }
      final p = await Geolocator.requestPermission().timeout(
        _permissionTimeout,
        onTimeout: () => current,
      );
      return _map(p);
    } catch (_) {
      return LocationPermissionUi.denied;
    }
  }

  LocationPermissionUi _map(LocationPermission p) {
    switch (p) {
      case LocationPermission.always:
      case LocationPermission.whileInUse:
        return LocationPermissionUi.granted;
      case LocationPermission.deniedForever:
        return LocationPermissionUi.deniedForever;
      case LocationPermission.denied:
      case LocationPermission.unableToDetermine:
        return LocationPermissionUi.denied;
    }
  }

  LocationSettings _settings({
    required int intervalSeconds,
    required double distanceFilter,
  }) {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return AndroidSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: distanceFilter.round(),
        intervalDuration: Duration(seconds: intervalSeconds),
      );
    }
    if (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS) {
      return AppleSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: distanceFilter.round(),
        pauseLocationUpdatesAutomatically: false,
        showBackgroundLocationIndicator: false,
      );
    }
    return LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: distanceFilter.round(),
    );
  }

  Future<LatLngPoint> getCurrent() async {
    try {
      try {
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high,
            timeLimit: Duration(seconds: 8),
          ),
        ).timeout(_fixTimeout);
        lastAccuracyMeters = pos.accuracy;
        if (!Validators.isValidLatLng(pos.latitude, pos.longitude)) {
          throw const AppException(ErrorMessages.invalidCoordinates);
        }
        return LatLngPoint(pos.latitude, pos.longitude);
      } on AppException {
        rethrow;
      } catch (_) {
        final last = await Geolocator.getLastKnownPosition()
            .timeout(_quickTimeout, onTimeout: () => null);
        // Only a recent last-known fix is acceptable as "current" location.
        if (last != null &&
            DateTime.now().difference(last.timestamp) <= _maxLastKnownAge &&
            Validators.isValidLatLng(last.latitude, last.longitude)) {
          lastAccuracyMeters = last.accuracy;
          return LatLngPoint(last.latitude, last.longitude);
        }
        throw const AppException(ErrorMessages.location);
      }
    } on AppException {
      rethrow;
    } catch (_) {
      throw const AppException(ErrorMessages.location);
    }
  }

  Stream<LatLngPoint> watch({
    int intervalSeconds = MapConstants.locationIntervalSeconds,
    double distanceFilter = MapConstants.locationDistanceFilterMeters,
  }) {
    unawaited(_sub?.cancel());
    _sub = null;
    final previous = _controller;
    _controller = null;
    if (previous != null && !previous.isClosed) {
      unawaited(previous.close());
    }
    final controller = StreamController<LatLngPoint>.broadcast();
    _controller = controller;
    _sub = Geolocator.getPositionStream(
      locationSettings: _settings(
        intervalSeconds: intervalSeconds,
        distanceFilter: distanceFilter,
      ),
    ).listen(
      (p) {
        lastAccuracyMeters = p.accuracy;
        _rememberHeading(p);
        if (!Validators.isValidLatLng(p.latitude, p.longitude)) return;
        if (!controller.isClosed) {
          controller.add(LatLngPoint(p.latitude, p.longitude));
        }
      },
      onError: (Object e, StackTrace st) {
        if (!controller.isClosed) controller.addError(e, st);
      },
    );
    return controller.stream;
  }

  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    final c = _controller;
    _controller = null;
    if (c != null && !c.isClosed) {
      await c.close();
    }
  }
}
