import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';

void main() {
  group('Enums and Extensions', () {
    test('RequestStatus active logic covers waiting and acknowledged', () {
      expect(RequestStatus.waiting.isActive, isTrue);
      expect(RequestStatus.acknowledged.isActive, isTrue);
      expect(RequestStatus.pickedUp.isActive, isFalse);
      expect(RequestStatus.cancelled.isActive, isFalse);
      expect(RequestStatus.expired.isActive, isFalse);
    });

    test('Direction values and opposites', () {
      expect(Direction.aToB.value, 'a_to_b');
      expect(Direction.bToA.value, 'b_to_a');
      expect(Direction.aToB.opposite, Direction.bToA);
      expect(Direction.bToA.opposite, Direction.aToB);
      expect(DirectionX.fromValue('a_to_b'), Direction.aToB);
      expect(DirectionX.fromValue('b_to_a'), Direction.bToA);
      expect(DirectionX.fromValue('unknown'), isNull);
    });
  });

  group('RouteConfig Model', () {
    test('parses GeoJSON LineString coordinates correctly [lng, lat] -> [lat, lng]', () {
      final json = {
        'id': 'route-1',
        'name': 'Ramallah - Al-Tira',
        'name_ar': 'رام الله - خربة الطيرة',
        'from_area': 'Ramallah',
        'from_area_ar': 'رام الله',
        'to_area': 'Khirbat al-Tira',
        'to_area_ar': 'خربة الطيرة',
        'version': 2,
        'route_geojson': {
          'type': 'LineString',
          'coordinates': [
            [35.2034, 31.9038],
            [35.1990, 31.9045],
            [35.1905, 31.9068],
          ],
        },
        'bounds': {
          'sw_lat': 31.9038,
          'sw_lng': 35.1905,
          'ne_lat': 31.9068,
          'ne_lng': 35.2034,
        },
      };

      final config = RouteConfig.fromJson(json);

      expect(config.id, 'route-1');
      expect(config.version, 2);
      expect(config.polylinePoints.length, 3);
      // Verify inversion from GeoJSON [lng, lat] to LatLngPoint(lat, lng)
      expect(config.polylinePoints[0].latitude, 31.9038);
      expect(config.polylinePoints[0].longitude, 35.2034);
      expect(config.polylinePoints[2].latitude, 31.9068);
      expect(config.polylinePoints[2].longitude, 35.1905);

      expect(config.bounds, isNotNull);
      expect(config.bounds!.center.latitude, closeTo(31.9053, 0.001));
      expect(config.bounds!.center.longitude, closeTo(35.1969, 0.001));
    });
  });

  group('PassengerRequest Model', () {
    test('isExpired and isActive logic', () {
      final activeReq = PassengerRequest(
        id: 'r1',
        passengerId: 'p1',
        serviceId: 's1',
        latitude: 31.905,
        longitude: 35.195,
        status: RequestStatus.waiting,
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 10)),
        createdAt: DateTime.now().toUtc(),
        updatedAt: DateTime.now().toUtc(),
      );
      expect(activeReq.isExpired, isFalse);
      expect(activeReq.isActive, isTrue);

      final expiredReq = activeReq.copyWith(
        expiresAt: DateTime.now().toUtc().subtract(const Duration(minutes: 1)),
      );
      expect(expiredReq.isExpired, isTrue);
      expect(expiredReq.isActive, isFalse);

      final ackReq = activeReq.copyWith(
        status: RequestStatus.acknowledged,
        acknowledgedBy: 'driver-1',
      );
      expect(ackReq.isActive, isTrue);

      final pickedUpReq = activeReq.copyWith(
        status: RequestStatus.pickedUp,
      );
      expect(pickedUpReq.isActive, isFalse);
    });
  });
}
