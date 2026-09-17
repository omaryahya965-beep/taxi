import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/utils/navigation_format.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/auth_provider.dart';
import 'package:service_map/providers/map_lines_provider.dart';
import 'package:service_map/providers/map_provider.dart';
import 'package:service_map/providers/passenger_eta_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/providers/pickup_navigation_provider.dart';
import 'package:service_map/services/map/map_models.dart';

import 'navigation_fakes.dart';

PassengerSession passengerSession({PassengerRequest? request, LatLngPoint driverAt = driverStart}) {
  final coming = me(position: driverAt);
  return PassengerSession(loading: false, myRequest: request, drivers: [coming], userLocation: passengerPoint);
}

void main() {
  late FakePassengerController passenger;
  late FakeNavigationRepository repo;
  late ProviderContainer container;
  late DateTime now;

  setUp(() {
    now = DateTime(2026, 1, 1, 12);
    passenger = FakePassengerController(passengerSession(request: waitingRequest()));
    repo = FakeNavigationRepository();
    container = ProviderContainer(overrides: [
      passengerControllerProvider.overrideWith(() => passenger),
      navigationRepositoryProvider.overrideWithValue(repo),
      navigationClockProvider.overrideWithValue(() => now),
    ]);
    container.listen(passengerEtaProvider, (_, _) {}, fireImmediately: true);
  });
  tearDown(() => container.dispose());

  test('waiting request: no ETA work at all', () async {
    await settle();
    expect(container.read(passengerEtaProvider).active, isFalse);
    expect(repo.calls, isEmpty);
    expect(container.read(passengerPickupLinesProvider), isEmpty);
  });

  test('acknowledged: ETA, distance and a light route preview', () async {
    passenger.emit(passengerSession(request: acknowledgedRequest()));
    await settle();

    final eta = container.read(passengerEtaProvider);
    expect(eta.active, isTrue);
    expect(repo.calls, ['req-1']);
    expect(NavigationFormat.distance(eta.route!.distanceM), '1.3 كم');
    expect(NavigationFormat.eta(eta.route!.durationS), 'حوالي 4 دقائق');

    final lines = container.read(passengerPickupLinesProvider);
    expect(lines.single.style, MapLineStyle.pickupPreview);

    // The coming driver is always on the passenger map, highlighted.
    final driverMarker = container.read(passengerMarkersProvider).singleWhere((m) => m.kind == MapMarkerKind.driver);
    expect(driverMarker.highlighted, isTrue);
  });

  test('ETA refreshes only when the driver moved enough', () async {
    passenger.emit(passengerSession(request: acknowledgedRequest()));
    await settle();
    expect(repo.calls, hasLength(1));

    now = now.add(const Duration(seconds: 25));
    passenger.emit(passengerSession(request: acknowledgedRequest(), driverAt: const LatLngPoint(31.905, 35.1905)));
    await settle();
    expect(repo.calls, hasLength(1), reason: '~50 m along the route is not worth a refresh');

    passenger.emit(passengerSession(request: acknowledgedRequest(), driverAt: const LatLngPoint(31.905, 35.193)));
    await settle();
    expect(repo.calls, hasLength(2), reason: '~280 m moved → refresh');
  });

  test('routing failure keeps the acknowledged view and reports failure', () async {
    repo.outcomes.add((_) => routingDown());
    passenger.emit(passengerSession(request: acknowledgedRequest()));
    await settle();
    final eta = container.read(passengerEtaProvider);
    expect(eta.active, isTrue);
    expect(eta.failed, isTrue);
    expect(container.read(passengerControllerProvider).isAcknowledged, isTrue);
  });

  test('terminal state clears ETA and preview immediately', () async {
    passenger.emit(passengerSession(request: acknowledgedRequest()));
    await settle();
    expect(container.read(passengerPickupLinesProvider), isNotEmpty);

    passenger.emit(passengerSession()); // picked up / cancelled / expired: request gone
    await settle();
    expect(container.read(passengerEtaProvider).active, isFalse);
    expect(container.read(passengerEtaProvider).route, isNull);
    expect(container.read(passengerPickupLinesProvider), isEmpty);
  });

  test('passenger map origin falls back to the service center, never a constant', () {
    const route = RouteConfig(
      id: 'svc-1',
      name: '',
      nameAr: '',
      fromArea: '',
      fromAreaAr: '',
      toArea: '',
      toAreaAr: '',
      configuredCenter: LatLngPoint(31.9, 35.19),
    );
    const far = PassengerSession(userLocation: LatLngPoint(32.8, 35.0), route: route);
    expect(far.mapOrigin, const LatLngPoint(31.9, 35.19));
    const near = PassengerSession(userLocation: LatLngPoint(31.901, 35.191), route: route);
    expect(near.mapOrigin, const LatLngPoint(31.901, 35.191));
    const nothing = PassengerSession();
    expect(nothing.mapOrigin, isNull);
    expect(RequestStatus.acknowledged.isActive, isTrue);
  });
}
