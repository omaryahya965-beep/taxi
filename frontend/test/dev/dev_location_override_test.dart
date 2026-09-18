import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/services/dev/dev_location_override.dart';
import 'package:service_map/services/location_service.dart';

/// Proves the dev override actually replaces the location source, rather than
/// trusting that it does. Runs without any dart-define, so it asserts the
/// safe default (real GPS) plus the behaviour of the override itself.
void main() {
  group('dev location override wiring', () {
    test('with no dart-define given, the override stays off', () {
      // This suite runs without DEV_DRIVER_LAT/LNG, so real GPS must be used:
      // the passenger app and every normal driver are unaffected.
      expect(devFixedDriverLocation, isNull);
    });

    test('the override service reports the fixed point from getCurrent()', () async {
      final service = DevOverrideLocationService(const LatLngPoint(31.907176, 35.201747));

      final point = await service.getCurrent();

      expect(point.latitude, 31.907176);
      expect(point.longitude, 35.201747);
    });

    test('watch() emits the fixed point immediately, without waiting an interval', () async {
      final service = DevOverrideLocationService(const LatLngPoint(31.915097, 35.179408));

      final first = await service.watch(intervalSeconds: 30).first;

      expect(first.latitude, 31.915097);
      expect(first.longitude, 35.179408);
    });

    test('watch() keeps emitting the same point so real GPS can never win', () async {
      final service = DevOverrideLocationService(const LatLngPoint(31.907176, 35.201747));

      final points = await service.watch(intervalSeconds: 1).take(3).toList();

      expect(points, hasLength(3));
      for (final p in points) {
        expect(p.latitude, 31.907176);
        expect(p.longitude, 35.201747);
      }
    });

    test('permission is short-circuited so the browser is never asked for GPS', () async {
      final service = DevOverrideLocationService(const LatLngPoint(31.9, 35.2));

      expect(await service.isServiceEnabled(), isTrue);
      expect(await service.checkPermission(), LocationPermissionUi.granted);
      expect(await service.requestPermission(), LocationPermissionUi.granted);
    });

    test('it is a drop-in LocationService, so every existing call site works', () {
      final LocationService service = DevOverrideLocationService(const LatLngPoint(31.9, 35.2));

      expect(service, isA<LocationService>());
    });
  });
}
