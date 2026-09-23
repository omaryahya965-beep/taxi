// The pickup-location selection flow ("أنا هون" step 2): GPS only seeds the
// marker, the passenger may move it by tap/drag within the service area, and
// only the CONFIRMED point is ever sent to the server. No timing assertions --
// only state transitions and what gets submitted.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/errors/app_exception.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/auth_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/providers/service_provider.dart';
import 'package:service_map/repositories/driver_repository.dart';
import 'package:service_map/repositories/passenger_repository.dart';
import 'package:service_map/services/location_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A ~1.1km square centered on (31.900, 35.200), used as the service-area
// polygon -- the exact same shape a real `service_area_geojson` response
// would produce, just small and hand-picked so "inside" / "outside" points
// are obvious.
const _areaRing = [
  LatLngPoint(31.895, 35.195),
  LatLngPoint(31.895, 35.205),
  LatLngPoint(31.905, 35.205),
  LatLngPoint(31.905, 35.195),
  LatLngPoint(31.895, 35.195),
];

const _insideA = LatLngPoint(31.900, 35.200); // initial GPS fix
const _insideB = LatLngPoint(31.902, 35.198); // a different, still-valid spot
const _outside = LatLngPoint(31.950, 35.250); // well outside the square
// Deliberately distinct from every GPS fix used below, so a test that lands
// here can only mean "no GPS fix was used", never a coincidental match.
const _center = LatLngPoint(31.899, 35.201);

RouteConfig _route() => const RouteConfig(
      id: 'svc-1',
      name: 'n',
      nameAr: 'م',
      fromArea: 'a',
      fromAreaAr: 'أ',
      toArea: 'b',
      toAreaAr: 'ب',
      isActive: true,
      configuredCenter: _center,
      serviceAreaShapes: [_areaRing],
    );

class _FakeLocation extends LocationService {
  _FakeLocation({this.granted = true});

  bool granted;
  final LatLngPoint _fix = _insideA;
  int getCurrentCalls = 0;
  final ctl = StreamController<LatLngPoint>.broadcast();

  @override
  Future<bool> isServiceEnabled() async => true;
  @override
  Future<LocationPermissionUi> checkPermission() async =>
      granted ? LocationPermissionUi.granted : LocationPermissionUi.denied;
  @override
  Future<LocationPermissionUi> requestPermission() async =>
      granted ? LocationPermissionUi.granted : LocationPermissionUi.denied;
  @override
  Future<LatLngPoint?> getLastKnownFresh() async => null;
  @override
  Future<LatLngPoint> getCurrent() async {
    getCurrentCalls++;
    if (!granted) throw const AppException('تعذر الوصول إلى موقعك');
    return _fix;
  }

  @override
  Stream<LatLngPoint> watch({int intervalSeconds = 5, double distanceFilter = 0}) => ctl.stream;
  @override
  Future<void> stop() async {}
}

class _FakePassengers implements PassengerRepository {
  final waitHereCalls = <({double lat, double lng})>[];
  bool rejectOutsideArea = false;

  @override
  Future<PassengerRequest> waitHere({
    required String passengerId,
    required String serviceId,
    required double latitude,
    required double longitude,
    Direction? direction,
  }) async {
    waitHereCalls.add((lat: latitude, lng: longitude));
    final now = DateTime.now().toUtc();
    return PassengerRequest(
      id: 'req-1',
      passengerId: passengerId,
      serviceId: serviceId,
      latitude: latitude,
      longitude: longitude,
      status: RequestStatus.waiting,
      direction: direction,
      expiresAt: now.add(const Duration(minutes: 20)),
      createdAt: now,
      updatedAt: now,
    );
  }

  @override
  Stream<List<PassengerRequest>> watchWaiting(String serviceId, {Direction? direction}) => const Stream.empty();
  @override
  Future<PassengerRequest?> activeFor({
    required String passengerId,
    required String serviceId,
    Direction? direction,
  }) async =>
      null;
  @override
  Future<void> cancel(String requestId) async {}
  final heartbeatCalls = <String>[];
  @override
  Future<void> heartbeat(String requestId) async => heartbeatCalls.add(requestId);
  @override
  Future<void> disposeWatch() async {}
}

/// PassengerController.build() reads driverRepositoryProvider to watch the
/// fleet; irrelevant to pickup-selection itself, so every call besides the
/// one watch it needs falls through to noSuchMethod.
class _FakeDrivers implements DriverRepository {
  @override
  Stream<List<Driver>> watchActiveForService(String serviceId, {Direction? direction}) => const Stream.empty();
  @override
  Future<void> disposeWatch() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _Session extends SessionNotifier {
  @override
  SessionState build() => const SessionState(user: AppUser(id: 'u1', email: 'd@x.test'), loading: false);
}

Future<(ProviderContainer, _FakePassengers, _FakeLocation)> _setup({bool gpsGranted = true}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final passengers = _FakePassengers();
  final location = _FakeLocation(granted: gpsGranted);
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    sessionProvider.overrideWith(_Session.new),
    passengerRepositoryProvider.overrideWithValue(passengers),
    driverRepositoryProvider.overrideWithValue(_FakeDrivers()),
    locationServiceProvider.overrideWithValue(location),
    routeConfigProvider.overrideWith((ref) async => _route()),
  ]);
  addTearDown(container.dispose);
  await container.read(selectedServiceProvider.notifier).select(const ServiceRoute(
        id: 'svc-1',
        name: 'n',
        nameAr: 'م',
        fromArea: 'a',
        fromAreaAr: 'أ',
        toArea: 'b',
        toAreaAr: 'ب',
        isActive: true,
      ));
  container.read(passengerControllerProvider); // build -> hydrate
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return (container, passengers, location);
}

void main() {
  test('GPS initializes the pickup marker at the fresh fix', () async {
    final (c, _, _) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);

    await controller.beginPickupSelection();

    final sel = c.read(passengerControllerProvider).pickupSelection;
    expect(sel, isNotNull);
    expect(sel!.selected, _insideA);
    expect(sel.gpsAvailable, isTrue);
    expect(sel.gpsOrigin, _insideA);
  });

  test('tapping the map moves the marker to a valid point', () async {
    final (c, _, _) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();

    controller.updatePickupSelection(_insideB);

    final sel = c.read(passengerControllerProvider).pickupSelection;
    expect(sel!.selected, _insideB);
    expect(sel.outOfRange, isFalse);
  });

  test('dragging the marker through several in-range points tracks every one', () async {
    final (c, _, _) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();

    // A drag delivers a stream of intermediate positions, same call as a tap.
    const path = [
      LatLngPoint(31.901, 35.199),
      LatLngPoint(31.902, 35.198),
      LatLngPoint(31.903, 35.197),
    ];
    for (final p in path) {
      controller.updatePickupSelection(p);
      expect(c.read(passengerControllerProvider).pickupSelection!.outOfRange, isFalse);
    }

    expect(c.read(passengerControllerProvider).pickupSelection!.selected, path.last);
  });

  test('a point outside the service area is rejected and the marker does not move', () async {
    final (c, _, _) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();
    controller.updatePickupSelection(_insideB);

    controller.updatePickupSelection(_outside);

    final sel = c.read(passengerControllerProvider).pickupSelection;
    expect(sel!.selected, _insideB, reason: 'the last valid point is kept, not the rejected one');
    expect(sel.outOfRange, isTrue);
  });

  test('"استخدام موقعي الحالي" restores the latest GPS coordinates', () async {
    final (c, _, location) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();
    controller.updatePickupSelection(_insideB);
    expect(c.read(passengerControllerProvider).pickupSelection!.selected, _insideB);

    // The device has since moved: a new fix arrives through the live GPS
    // stream (which keeps running during selection).
    const movedFix = LatLngPoint(31.9005, 35.2005);
    location.ctl.add(movedFix);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    await controller.resetPickupToGps();

    final sel = c.read(passengerControllerProvider).pickupSelection;
    expect(sel!.selected, movedFix);
    expect(sel.gpsAvailable, isTrue);
    expect(sel.outOfRange, isFalse);
  });

  test('confirming sends the manually selected point, not the original GPS fix', () async {
    final (c, passengers, _) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();
    controller.updatePickupSelection(_insideB);

    await controller.confirmPickup();

    expect(passengers.waitHereCalls, hasLength(1));
    expect(passengers.waitHereCalls.single.lat, _insideB.latitude);
    expect(passengers.waitHereCalls.single.lng, _insideB.longitude);
    expect(c.read(passengerControllerProvider).myRequest, isNotNull);
    expect(c.read(passengerControllerProvider).pickupSelection, isNull,
        reason: 'selection closes once the request is created');
  });

  test('a manually placed marker is not overwritten by a later GPS update', () async {
    final (c, _, location) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();
    controller.updatePickupSelection(_insideB);

    // The device's live GPS stream keeps emitting while selection is open.
    location.ctl.add(const LatLngPoint(31.9009, 35.1991));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final session = c.read(passengerControllerProvider);
    expect(session.pickupSelection!.selected, _insideB, reason: 'the manual choice must stick');
    expect(session.userLocation, const LatLngPoint(31.9009, 35.1991),
        reason: 'the blue GPS dot itself still updates independently');
  });

  test('GPS denied still allows a valid manual selection to be confirmed', () async {
    final (c, passengers, _) = await _setup(gpsGranted: false);
    final controller = c.read(passengerControllerProvider.notifier);

    await controller.beginPickupSelection();
    final sel = c.read(passengerControllerProvider).pickupSelection;
    expect(sel, isNotNull);
    expect(sel!.gpsAvailable, isFalse, reason: 'no GPS fix could be obtained');
    expect(sel.selected, _center, reason: 'falls back to the service center, not a fake GPS point');

    controller.updatePickupSelection(_insideB);
    await controller.confirmPickup();

    expect(passengers.waitHereCalls.single.lat, _insideB.latitude);
    expect(c.read(passengerControllerProvider).myRequest, isNotNull);
  });

  test('duplicate "أنا هون": a second beginPickupSelection while one is open is a no-op', () async {
    final (c, _, _) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();
    controller.updatePickupSelection(_insideB);

    await controller.beginPickupSelection();

    expect(c.read(passengerControllerProvider).pickupSelection!.selected, _insideB,
        reason: 'a second call must not reset the in-progress selection back to GPS');
  });

  test('duplicate "أنا هون": beginPickupSelection is a no-op once already waiting', () async {
    final (c, _, _) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();
    await controller.confirmPickup();
    expect(c.read(passengerControllerProvider).isWaiting, isTrue);

    await controller.beginPickupSelection();

    expect(c.read(passengerControllerProvider).pickupSelection, isNull,
        reason: 'already waiting -- pressing "أنا هون" again must cancel, not reopen selection');
  });

  test('cancelling pickup selection discards it without creating a request', () async {
    final (c, passengers, _) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();
    controller.updatePickupSelection(_insideB);

    controller.cancelPickupSelection();

    expect(c.read(passengerControllerProvider).pickupSelection, isNull);
    expect(c.read(passengerControllerProvider).myRequest, isNull);
    expect(passengers.waitHereCalls, isEmpty);
  });
}
