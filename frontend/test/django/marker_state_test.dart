import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/driver_provider.dart';
import 'package:service_map/providers/map_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/services/map/map_models.dart';

import 'fakes.dart';

class _FixedPassengerController extends PassengerController {
  _FixedPassengerController(this.initial);
  final PassengerSession initial;

  @override
  PassengerSession build() => initial;
}

class _FixedDriverController extends DriverController {
  _FixedDriverController(this.initial);
  final DriverSession initial;

  @override
  DriverSession build() => initial;
}

void main() {
  // Pickup point inside the Ramallah service area.
  const pickupLat = 31.9051234567891;
  const pickupLng = 35.1981234567891;
  final pickup = DjangoMappers.passengerRequest(
    requestJson(id: 'r1', latitude: pickupLat, longitude: pickupLng, passengerId: 'guest-1'),
  );

  List<MapMarkerData> passengerMarkers(LatLngPoint live) {
    final container = ProviderContainer(overrides: [
      passengerControllerProvider.overrideWith(
        () => _FixedPassengerController(PassengerSession(loading: false, myRequest: pickup, userLocation: live)),
      ),
    ]);
    addTearDown(container.dispose);
    return container.read(passengerMarkersProvider);
  }

  test('passenger at pickup spot sees one marker at the exact submitted point', () {
    final markers = passengerMarkers(const LatLngPoint(pickupLat + 0.00003, pickupLng)); // ~3 m
    expect(markers.where((m) => m.kind == MapMarkerKind.user), isEmpty);
    final waiting = markers.singleWhere((m) => m.kind == MapMarkerKind.passenger);
    expect(waiting.position.latitude, pickupLat);
    expect(waiting.position.longitude, pickupLng);
  });

  test('passenger who walked away sees live GPS and pickup marker separately', () {
    final markers = passengerMarkers(const LatLngPoint(pickupLat + 0.0005, pickupLng)); // ~55 m
    expect(markers.where((m) => m.kind == MapMarkerKind.user), hasLength(1));
    expect(markers.where((m) => m.kind == MapMarkerKind.passenger), hasLength(1));
  });

  test('driver markers and waiting count come from the same list', () {
    final ack = DjangoMappers.passengerRequest(
      requestJson(id: 'r2', status: 'acknowledged', acknowledgedBy: 'driver-1'),
    );
    final now = DateTime.now().toUtc();
    final me = Driver(
      id: 'driver-1',
      userId: 'user-1',
      serviceId: 'svc-1',
      vehicleNumber: 'R-101',
      status: DriverStatus.available,
      availableSeats: 4,
      direction: Direction.aToB,
      latitude: 31.9038,
      longitude: 35.2034,
      createdAt: now,
      updatedAt: now,
    );
    final session = DriverSession(driver: me, waiting: [pickup], acknowledged: [ack], tracking: true);
    final container = ProviderContainer(overrides: [
      driverControllerProvider.overrideWith(() => _FixedDriverController(session)),
    ]);
    addTearDown(container.dispose);

    final markers = container.read(driverMarkersProvider);
    final waitingMarkers = markers.where((m) => m.kind == MapMarkerKind.passengerWaiting).toList();
    expect(waitingMarkers, hasLength(session.waiting.length));
    expect(waitingMarkers.single.position.latitude, pickupLat);
    final acked = markers.singleWhere((m) => m.kind == MapMarkerKind.passengerAcknowledged);
    expect(acked.acknowledgedByMe, isTrue);
  });
}
