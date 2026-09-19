// Regression coverage for two mobile-startup bugs:
//  1. a fake self-location marker rendered at the service center before a
//     real GPS fix exists, which then visibly "jumped" once the real fix
//     arrived;
//  2. no single, coherent camera-startup rule (fit bounds once, then center
//     on the first real fix at most once, never fighting a manual pan).
// See docs/MAPS_AND_GEO.md "Mobile startup".
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/map_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/services/map/map_models.dart';

import 'django/fakes.dart';

class _FixedPassengerController extends PassengerController {
  _FixedPassengerController(this.initial);
  final PassengerSession initial;

  @override
  PassengerSession build() => initial;
}

const _serviceCenter = LatLngPoint(31.905, 35.197);
const _realGpsFix = LatLngPoint(31.9051234567891, 35.1981234567891);

List<MapMarkerData> _passengerMarkers(PassengerSession session) {
  final container = ProviderContainer(overrides: [
    passengerControllerProvider.overrideWith(() => _FixedPassengerController(session)),
  ]);
  addTearDown(container.dispose);
  return container.read(passengerMarkersProvider);
}

void main() {
  group('no fake self-location marker before a real GPS fix', () {
    test('userLocation null -> no user marker, even with a route center available', () {
      final route = RouteConfig.fromJson({
        'id': 'svc-1',
        'name_ar': 'م',
        'start_name': 'أ',
        'end_name': 'ب',
        'center': {'lat': _serviceCenter.latitude, 'lng': _serviceCenter.longitude},
      });
      final markers = _passengerMarkers(PassengerSession(loading: false, route: route, userLocation: null));

      expect(markers.where((m) => m.kind == MapMarkerKind.user), isEmpty);
    });

    test('a real GPS fix adds the self marker at the real coordinates, not the service center', () {
      final route = RouteConfig.fromJson({
        'id': 'svc-1',
        'name_ar': 'م',
        'start_name': 'أ',
        'end_name': 'ب',
        'center': {'lat': _serviceCenter.latitude, 'lng': _serviceCenter.longitude},
      });
      final markers = _passengerMarkers(
        PassengerSession(loading: false, route: route, userLocation: _realGpsFix),
      );

      final user = markers.singleWhere((m) => m.kind == MapMarkerKind.user);
      expect(user.position.latitude, _realGpsFix.latitude);
      expect(user.position.longitude, _realGpsFix.longitude);
      // Never the service center masquerading as "your location".
      expect(user.position.latitude, isNot(_serviceCenter.latitude));
    });

    test('mapOrigin (camera framing) may fall back to the service center, but the marker never does', () {
      final route = RouteConfig.fromJson({
        'id': 'svc-1',
        'name_ar': 'م',
        'start_name': 'أ',
        'end_name': 'ب',
        'center': {'lat': _serviceCenter.latitude, 'lng': _serviceCenter.longitude},
      });
      final session = PassengerSession(loading: false, route: route, userLocation: null);

      // mapOrigin is allowed to be the service center (used for camera/nearby
      // filtering only) -- but that must never leak into the rendered marker.
      expect(session.mapOrigin, isNotNull);
      expect(_passengerMarkers(session).where((m) => m.kind == MapMarkerKind.user), isEmpty);
    });

    test("the passenger's own active-request marker is unaffected by GPS state", () {
      final req = DjangoMappers.passengerRequest(
        requestJson(id: 'r1', latitude: _realGpsFix.latitude, longitude: _realGpsFix.longitude),
      );
      final markers = _passengerMarkers(PassengerSession(loading: false, myRequest: req, userLocation: null));

      final waiting = markers.singleWhere((m) => m.kind == MapMarkerKind.passenger);
      expect(waiting.position.latitude, _realGpsFix.latitude);
    });
  });
}
