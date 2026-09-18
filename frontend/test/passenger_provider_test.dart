import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/repositories/django/django_mappers.dart';

import 'django/fakes.dart';

const _passengerPoint = LatLngPoint(31.9051, 35.2040);

Driver _driverAt(String id, double lat, double lng) {
  final now = DateTime.now().toUtc();
  return Driver(
    id: id,
    userId: 'user-$id',
    serviceId: 'svc-1',
    vehicleNumber: id,
    status: DriverStatus.available,
    availableSeats: 4,
    direction: Direction.aToB,
    latitude: lat,
    longitude: lng,
    lastSeen: now,
    createdAt: now,
    updatedAt: now,
  );
}

PassengerRequest _waitingRequest() =>
    DjangoMappers.passengerRequest(requestJson(id: 'req-1', latitude: _passengerPoint.latitude, longitude: _passengerPoint.longitude));

void main() {
  group('passenger view: every active driver is shown, none singled out', () {
    test('while waiting, nearby drivers are shown', () {
      final session = PassengerSession(
        myRequest: _waitingRequest(),
        drivers: [_driverAt('d1', 31.9051, 35.2040), _driverAt('d2', 31.9052, 35.2041)],
        userLocation: _passengerPoint,
      );

      expect(session.isWaiting, isTrue);
      expect(session.nearbyDrivers, hasLength(2));
    });

    test('a far-away driver outside the nearby radius is filtered out', () {
      final session = PassengerSession(
        myRequest: _waitingRequest(),
        drivers: [_driverAt('far', 32.5, 35.9)],
        userLocation: _passengerPoint,
      );

      expect(session.nearbyDrivers, isEmpty);
    });

    test('no active request still shows nearby drivers (idle browsing)', () {
      final session = PassengerSession(
        myRequest: null,
        drivers: [_driverAt('d1', 31.9051, 35.2040)],
        userLocation: _passengerPoint,
      );

      expect(session.nearbyDrivers.map((d) => d.id), ['d1']);
    });
  });
}
