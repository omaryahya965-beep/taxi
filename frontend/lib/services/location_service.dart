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
    } catch (e) {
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
      var p = await Geolocator.requestPermission().timeout(
        _permissionTimeout,
        onTimeout: () => current,
      );
      if (kIsWeb &&
          (p == LocationPermission.denied || p == LocationPermission.deniedForever)) {
        // Flutter Web's requestPermission reports EVERY error of its probe
        // getCurrentPosition (position unavailable, timeout, ...) as
        // "denied forever". Ask the browser what the permission really is: if
        // it is granted, the failure was not a refusal and location must
        // still be attempted (approximate/slow fixes are not "no permission").
        final actual = await Geolocator.checkPermission()
            .timeout(_quickTimeout, onTimeout: () => p);
        if (actual == LocationPermission.whileInUse || actual == LocationPermission.always) {
          p = actual;
        }
      }
      return _map(p);
    } catch (e) {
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

  /// The OS's cached position, only if it is within the freshness window
  /// (2 minutes) -- available instantly, unlike a cold [getCurrent]. Null when
  /// there is none, it is too old, or the platform has no such cache (web).
  Future<LatLngPoint?> getLastKnownFresh() async {
    try {
      final last = await Geolocator.getLastKnownPosition()
          .timeout(_quickTimeout, onTimeout: () => null);
      if (last != null &&
          DateTime.now().difference(last.timestamp) <= _maxLastKnownAge &&
          Validators.isValidLatLng(last.latitude, last.longitude)) {
        lastAccuracyMeters = last.accuracy;
        return LatLngPoint(last.latitude, last.longitude);
      }
    } catch (_) {}
    return null;
  }

  Future<LatLngPoint> _read({
    required LocationAccuracy accuracy,
    required Duration limit,
    required String label,
  }) async {
    final pos = await Geolocator.getCurrentPosition(
      locationSettings: LocationSettings(accuracy: accuracy, timeLimit: limit),
    ).timeout(limit + const Duration(seconds: 3));
    lastAccuracyMeters = pos.accuracy;
    if (!Validators.isValidLatLng(pos.latitude, pos.longitude)) {
      throw const AppException(ErrorMessages.invalidCoordinates);
    }
    return LatLngPoint(pos.latitude, pos.longitude);
  }

  Future<LatLngPoint> getCurrent() async {
    try {
      try {
        // Precise first. The limit also covers the time a user takes to answer
        // the browser's permission prompt.
        return await _read(
          accuracy: LocationAccuracy.high,
          limit: const Duration(seconds: 12),
          label: 'high',
        );
      } on AppException {
        rethrow;
      } catch (e) {
        if (e is PermissionDeniedException) rethrow;
        // Precise fix unavailable/slow (Safari often reports "position
        // unavailable" or times out for high accuracy): an approximate fix is
        // still a location and must not be treated as "no location".
        try {
          return await _read(
            accuracy: LocationAccuracy.low,
            limit: const Duration(seconds: 10),
            label: 'low',
          );
        } on AppException {
          rethrow;
        } catch (e2) {
          if (e2 is PermissionDeniedException) rethrow;
        }
        try {
          final last = await Geolocator.getLastKnownPosition()
              .timeout(_quickTimeout, onTimeout: () => null);
          // Only a recent last-known fix is acceptable as "current" location.
          if (last != null &&
              DateTime.now().difference(last.timestamp) <= _maxLastKnownAge &&
              Validators.isValidLatLng(last.latitude, last.longitude)) {
            lastAccuracyMeters = last.accuracy;
            return LatLngPoint(last.latitude, last.longitude);
          }
        } catch (_) {
          // No usable last-known position (unsupported on web): fall through.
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
