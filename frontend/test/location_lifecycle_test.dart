// GPS lifecycle vs service lifecycle: the physical device location (fix, OS
// stream, readiness) is session state owned by DeviceLocationSession and must
// survive choosing / clearing / re-choosing a service. Only service state
// (realtime partition, markers, driver record) is reset on a real line change.
// No timing assertions -- only which calls happen.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/auth_provider.dart';
import 'package:service_map/providers/device_location_provider.dart';
import 'package:service_map/providers/driver_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/providers/service_provider.dart';
import 'package:service_map/repositories/driver_report_repository.dart';
import 'package:service_map/repositories/driver_repository.dart';
import 'package:service_map/repositories/passenger_repository.dart';
import 'package:service_map/services/location_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _events = <String>[];

Driver _driver(String serviceId, {DriverStatus status = DriverStatus.offline}) {
  final now = DateTime.now().toUtc();
  return Driver(
    id: 'drv-$serviceId',
    userId: 'u1',
    serviceId: serviceId,
    vehicleNumber: 'V1',
    status: status,
    availableSeats: 4,
    direction: Direction.aToB,
    latitude: 31.9,
    longitude: 35.2,
    lastSeen: now,
    createdAt: now,
    updatedAt: now,
  );
}

class _Drivers implements DriverRepository {
  @override
  Future<Driver?> getByUserAndService({required String userId, required String serviceId}) async =>
      _driver(serviceId);
  @override
  Future<Driver> startService({
    required Driver driver,
    required double latitude,
    required double longitude,
    Direction? direction,
  }) async {
    _events.add('start ${driver.serviceId} $latitude,$longitude');
    return _driver(driver.serviceId, status: DriverStatus.available);
  }

  @override
  Future<Driver> endService(String driverId) async => _driver('batin');
  @override
  Future<Driver> updateLocation({
    required String driverId,
    required double latitude,
    required double longitude,
    required int availableSeats,
    double? heading,
  }) async =>
      _driver('batin', status: DriverStatus.available);
  @override
  Stream<List<Driver>> watchActiveForService(String serviceId, {Direction? direction}) => const Stream.empty();
  @override
  Future<void> disposeWatch() async {}
  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError();
}

class _Passengers implements PassengerRepository {
  @override
  Stream<List<PassengerRequest>> watchWaiting(String serviceId, {Direction? direction}) {
    late StreamController<List<PassengerRequest>> c;
    c = StreamController<List<PassengerRequest>>(
      onListen: () => _events.add('subscribe $serviceId'),
      onCancel: () => _events.add('unsubscribe $serviceId'),
    );
    return c.stream;
  }

  @override
  Future<PassengerRequest?> activeFor({
    required String passengerId,
    required String serviceId,
    Direction? direction,
  }) async =>
      null;
  @override
  Future<void> disposeWatch() async {}
  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError();
}

class _Reports implements DriverReportRepository {
  @override
  dynamic noSuchMethod(Invocation i) async {}
}

class _Location extends LocationService {
  int getCurrentCalls = 0;
  int watchStarts = 0;
  int stops = 0;

  @override
  Future<bool> isServiceEnabled() async => true;
  @override
  Future<LocationPermissionUi> checkPermission() async => LocationPermissionUi.granted;
  @override
  Future<LocationPermissionUi> requestPermission() async => LocationPermissionUi.granted;
  @override
  Future<LatLngPoint?> getLastKnownFresh() async => null;
  @override
  Future<LatLngPoint> getCurrent() async {
    getCurrentCalls++;
    return const LatLngPoint(31.902012, 35.202629);
  }

  @override
  Stream<LatLngPoint> watch({int intervalSeconds = 5, double distanceFilter = 0}) {
    watchStarts++;
    return const Stream.empty();
  }

  @override
  Future<void> stop() async {
    stops++;
  }
}

class _SignedIn extends SessionNotifier {
  @override
  SessionState build() => const SessionState(user: AppUser(id: 'u1', email: 'd@x.test'), loading: false);
  void logout() => state = const SessionState(loading: false);
}

ServiceRoute _svc(String id) => ServiceRoute(
      id: id,
      name: id,
      nameAr: id,
      fromArea: 'a',
      fromAreaAr: 'أ',
      toArea: 'b',
      toAreaAr: 'ب',
      isActive: true,
    );

Future<void> _pump() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<(ProviderContainer, _Location)> _open() async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final location = _Location();
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    sessionProvider.overrideWith(_SignedIn.new),
    driverRepositoryProvider.overrideWithValue(_Drivers()),
    passengerRepositoryProvider.overrideWithValue(_Passengers()),
    reportRepositoryProvider.overrideWithValue(_Reports()),
    locationServiceProvider.overrideWithValue(location),
  ]);
  addTearDown(container.dispose);
  await container.read(selectedServiceProvider.notifier).select(_svc('batin'));
  container.read(driverControllerProvider);
  await _pump();
  _events.clear();
  return (container, location);
}

void main() {
  setUp(_events.clear);

  test('fresh GPS survives clearing and re-selecting the SAME service; Start reuses it', () async {
    final (c, loc) = await _open();
    final getCurrentBefore = loc.getCurrentCalls;
    expect(loc.watchStarts, 1);
    expect(c.read(driverControllerProvider).gpsReady, isTrue);

    final sel = c.read(selectedServiceProvider.notifier);
    sel.clear(); // navigation to the selection screen
    expect(c.read(driverControllerProvider).gpsReady, isTrue, reason: 'navigation is not a GPS event');
    await _pump();
    expect(c.read(driverControllerProvider).gpsReady, isTrue);
    await sel.select(_svc('batin'));
    await _pump();

    expect(loc.watchStarts, 1, reason: 'the OS stream is never restarted by service selection');
    expect(loc.stops, 0);
    expect(loc.getCurrentCalls, getCurrentBefore, reason: 'no new OS fix caused by reselection');
    final s = c.read(driverControllerProvider);
    expect(s.gpsReady, isTrue);
    expect(s.driver, isNotNull);

    await c.read(driverControllerProvider.notifier).startService();
    expect(loc.getCurrentCalls, getCurrentBefore, reason: 'Start after reselection uses the preserved fix');
    expect(_events.where((e) => e.startsWith('start')), ['start batin 31.902012,35.202629']);
  });

  test('a real service switch keeps the fix and stream, replaces only the realtime partition', () async {
    final (c, loc) = await _open();
    final getCurrentBefore = loc.getCurrentCalls;
    _events.clear();

    await c.read(selectedServiceProvider.notifier).select(_svc('tira'));
    await _pump();

    expect(loc.watchStarts, 1);
    expect(loc.stops, 0);
    expect(loc.getCurrentCalls, getCurrentBefore);
    expect(_events, containsAllInOrder(['unsubscribe batin', 'subscribe tira']));
    final s = c.read(driverControllerProvider);
    expect(s.driver?.serviceId, 'tira', reason: 'driver record belongs to the new line');
    expect(s.waiting, isEmpty, reason: 'no previous-service markers survive');
    expect(s.tracking, isFalse);
    expect(s.gpsReady, isTrue);

    await c.read(driverControllerProvider.notifier).startService();
    expect(loc.getCurrentCalls, getCurrentBefore);
    expect(_events.where((e) => e.startsWith('start')), ['start tira 31.902012,35.202629']);
  });

  test('end-service does not stop the device location', () async {
    final (c, loc) = await _open();
    final ctl = c.read(driverControllerProvider.notifier);
    await ctl.startService();
    await ctl.endService();
    await _pump();
    expect(loc.stops, 0);
    expect(c.read(driverControllerProvider).gpsReady, isTrue);
  });

  test('end-service then immediate Start: same stream, same fix, gpsReady stays true, no new GPS request', () async {
    final (c, loc) = await _open();
    final device = c.read(deviceLocationProvider);
    final ctl = c.read(driverControllerProvider.notifier);
    final fixBefore = device.freshFix;
    expect(fixBefore, isNotNull);
    final getCurrentBefore = loc.getCurrentCalls;
    final watchBefore = loc.watchStarts;

    final readiness = <bool>[];
    c.listen<bool>(driverControllerProvider.select((s) => s.gpsReady), (_, v) => readiness.add(v));

    await ctl.startService();
    await ctl.endService();
    // The button state right after the server confirmed the end: Start, ready.
    var s = c.read(driverControllerProvider);
    expect(s.tracking, isFalse);
    expect(s.gpsReady, isTrue);
    expect(s.loading, isFalse);
    _events.clear();

    await ctl.startService(); // immediately, no pause

    expect(readiness, isNot(contains(false)), reason: 'never showed the locating state');
    expect(loc.watchStarts, watchBefore, reason: 'GPS stream not restarted');
    expect(loc.stops, 0, reason: 'GPS stream not stopped');
    expect(loc.getCurrentCalls, getCurrentBefore, reason: 'no getCurrentPosition');
    expect(device.freshFix, same(fixBefore), reason: 'latest fix untouched');
    expect(_events.where((e) => e.startsWith('start')), ['start batin 31.902012,35.202629'],
        reason: 'second start POSTed the same preserved fix');
    s = c.read(driverControllerProvider);
    expect(s.tracking, isTrue);
    expect(s.gpsReady, isTrue);
  });

  test('logout stops the location stream and forgets the fix', () async {
    final (c, loc) = await _open();
    final device = c.read(deviceLocationProvider);
    expect(device.freshFix, isNotNull);

    (c.read(sessionProvider.notifier) as _SignedIn).logout();
    await _pump();

    expect(loc.stops, greaterThan(0));
    expect(device.watching, isFalse);
    expect(device.freshFix, isNull);
    expect(device.ready.value, isFalse);
  });

  test('passenger: service switch keeps the physical fix but stops and restarts the GPS watch', () async {
    // A passenger's GPS watch is tied to actually being on a line, not to the
    // device session itself (unlike a driver's, which stays warm across a
    // shift): switching lines must never leave the OLD line's watch running
    // in the background -- see the passenger presence lifecycle audit. The
    // cached physical fix is still device-level state and survives the
    // switch, so the new line's watch resumes instantly with no new OS
    // fix request.
    final (c, loc) = await _open();
    // Passenger opens after the driver warm-up already produced a fix.
    c.read(passengerControllerProvider);
    await _pump();
    final getCurrentBefore = loc.getCurrentCalls;
    final stopsBefore = loc.stops;
    final fixBefore = c.read(passengerControllerProvider).userLocation;
    expect(fixBefore, isNotNull);

    await c.read(selectedServiceProvider.notifier).select(_svc('tira'));
    await _pump();

    expect(c.read(passengerControllerProvider).userLocation, fixBefore,
        reason: 'the physical fix itself is not reset by a line change');
    expect(loc.getCurrentCalls, getCurrentBefore,
        reason: 'the cached fix is still fresh, so no new OS fix request is needed');
    expect(loc.stops, greaterThan(stopsBefore),
        reason: 'the old line\'s GPS watch must be stopped, not left running');
  });
}
