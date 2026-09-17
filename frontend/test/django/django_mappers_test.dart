import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/repositories/django/django_mappers.dart';

import 'fakes.dart';

void main() {
  group('REST mapping', () {
    test('driver-view passenger request maps without passenger identity, exact coordinates', () {
      final json = requestJson(id: 'r1', acknowledgedBy: 'd1', status: 'acknowledged');
      final req = DjangoMappers.passengerRequest(json);
      expect(req.id, 'r1');
      expect(req.passengerId, '');
      expect(req.status, RequestStatus.acknowledged);
      expect(req.direction, Direction.aToB);
      expect(req.acknowledgedBy, 'd1');
      expect(req.latitude, 31.9051234567891);
      expect(req.longitude, 35.1981234567891);
      expect(req.isActive, isTrue);
    });

    test('owner request keeps passenger id', () {
      final req = DjangoMappers.passengerRequest(requestJson(id: 'r1', passengerId: 'guest-9'));
      expect(req.passengerId, 'guest-9');
    });

    test('server driver status + seats map to app availability', () {
      Map<String, dynamic> driver(String status, int seats) => {
            'id': 'd1',
            'service_id': 'svc-1',
            'direction': 'b_to_a',
            'vehicle_number': 'R-101',
            'status': status,
            'available_seats': seats,
            'latitude': 31.9,
            'longitude': 35.2,
            'last_seen': DateTime.now().toUtc().toIso8601String(),
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          };
      expect(DjangoMappers.driver(driver('online', 4)).status, DriverStatus.available);
      expect(DjangoMappers.driver(driver('online', 1)).status, DriverStatus.almostFull);
      expect(DjangoMappers.driver(driver('busy', 0)).status, DriverStatus.full);
      expect(DjangoMappers.driver(driver('offline', 5)).status, DriverStatus.offline);
      final mapped = DjangoMappers.driver(driver('online', 4));
      expect(mapped.direction, Direction.bToA);
      expect(mapped.vehicleNumber, 'R-101');
      expect(mapped.isActiveNow(), isTrue);
    });

    test('service detail maps to ServiceRoute and RouteConfig with backend geometry', () {
      final json = {
        'id': 'svc-1',
        'slug': 'ramallah-khirbat-al-tira',
        'name_ar': 'رام الله - خربة الطيرة',
        'name_en': 'Ramallah - Khirbat al-Tira',
        'start_name': 'رام الله',
        'start_name_en': 'Ramallah',
        'end_name': 'خربة الطيرة',
        'end_name_en': 'Khirbat al-Tira',
        'is_active': true,
        'corridor_width_m': 300,
        'corridor_validation_enabled': false,
        'request_ttl_min': 20,
        'ack_ttl_min': 15,
        'default_zoom': 15.0,
        'min_zoom': 12.0,
        'max_zoom': 19.0,
        'version': 4,
        'route_geojson': {
          'type': 'LineString',
          'coordinates': [
            [35.2034, 31.9038],
            [35.199, 31.9045],
            [35.1905, 31.9068],
          ],
        },
        'bounds': {'sw_lat': 31.9038, 'sw_lng': 35.1905, 'ne_lat': 31.9068, 'ne_lng': 35.2034},
        'center': {'lat': 31.9053, 'lng': 35.19695},
      };
      final route = DjangoMappers.serviceRoute(json);
      expect(route.nameAr, 'رام الله - خربة الطيرة');
      expect(route.fromAreaAr, 'رام الله');
      expect(route.toAreaAr, 'خربة الطيرة');
      expect(route.version, 4);

      final config = DjangoMappers.routeConfig(json);
      expect(config.polylinePoints, hasLength(3));
      expect(config.polylinePoints.first.latitude, 31.9038);
      expect(config.polylinePoints.first.longitude, 35.2034);
      expect(config.minZoom, 12.0);
      expect(config.bounds!.neLng, 35.2034);
      expect(config.version, 4);
    });

    test('service without geometry has no hardcoded fallback polyline', () {
      final config = DjangoMappers.routeConfig({
        'id': 'svc-1',
        'name_ar': 'رام الله - خربة الطيرة',
        'start_name': 'رام الله',
        'end_name': 'خربة الطيرة',
        'end_name_en': 'Khirbat al-Tira',
        'route_geojson': null,
        'bounds': null,
        'center': {'lat': 31.905, 'lng': 35.197},
      });
      expect(config.polylinePoints, isEmpty);
      expect(config.center!.latitude, 31.905);
    });
  });
}
