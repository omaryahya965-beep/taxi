import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/constants/app_strings.dart';
import 'package:service_map/core/utils/validators.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';

void main() {
  test('seat count maps to driver status', () {
    expect(DriverStatusX.fromSeats(4), DriverStatus.available);
    expect(DriverStatusX.fromSeats(1), DriverStatus.almostFull);
    expect(DriverStatusX.fromSeats(0), DriverStatus.full);
  });

  test('driver without recent last_seen is not active', () {
    final now = DateTime.now().toUtc();
    Driver driver(Duration age) => Driver(
          id: 'd',
          userId: 'u',
          serviceId: 'svc-1',
          vehicleNumber: 'R-1',
          status: DriverStatus.available,
          availableSeats: 3,
          lastSeen: now.subtract(age),
          createdAt: now,
          updatedAt: now,
        );
    expect(driver(const Duration(seconds: 91)).isActiveNow(now: now), isFalse);
    final fresh = driver(const Duration(seconds: 10));
    expect(fresh.isActiveNow(now: now), isTrue);
    expect(fresh.copyWith(status: DriverStatus.offline).isActiveNow(now: now), isFalse);
  });

  test('distance helpers and nearby radius', () {
    final near = GeoUtils.distanceMeters(fromLat: 31.9038, fromLng: 35.2034, toLat: 31.905, toLng: 35.205);
    final far = GeoUtils.distanceMeters(fromLat: 31.9038, fromLng: 35.2034, toLat: 31.8697, toLng: 35.1239);
    expect(near, lessThan(MapConstants.nearbyPassengerRadiusMeters));
    expect(far, greaterThan(MapConstants.nearbyPassengerRadiusMeters));
    expect(GeoUtils.formatDistance(near), isNotEmpty);
    expect(
      GeoUtils.formatWaiting(DateTime.now().toUtc().subtract(const Duration(minutes: 8))),
      contains('8'),
    );
  });

  test('coordinate validation keeps full precision values valid', () {
    expect(Validators.isValidLatLng(31.9052847123, 35.1971234567), isTrue);
    expect(Validators.isValidLatLng(91, 35), isFalse);
    expect(Validators.isValidLatLng(null, 35), isFalse);
  });
}
