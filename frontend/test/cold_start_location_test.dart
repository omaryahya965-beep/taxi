// Cold-start location preparation (docs/REALTIME.md "Latency"): the driver
// dashboard starts acquiring a fix as soon as it opens, "ابدأ السيرفس" reuses
// it instead of asking the OS again, and with no fix yet the state says GPS is
// being prepared. No timing assertions -- only which calls happen and when.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/auth_provider.dart';
import 'package:service_map/providers/driver_provider.dart';
import 'package:service_map/providers/service_provider.dart';
import 'package:service_map/repositories/driver_report_repository.dart';
import 'package:service_map/repositories/driver_repository.dart';
import 'package:service_map/repositories/passenger_repository.dart';
import 'package:service_map/services/location_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _posts = <String>[];

Driver _driver({DriverStatus status = DriverStatus.offline}) {
  final now = DateTime.now().toUtc();
  return Driver(
    id: 'drv',
    userId: 'u1',
    serviceId: 'svc-1',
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
  Future<Driver?> getByUserAndService({required String userId, required String serviceId}) async => _driver();
  @override
  Future<Driver> startService({
    required Driver driver,
    required double latitude,
    required double longitude,
    Direction? direction,
  }) async {
    _posts.add('start $latitude,$longitude');
    return _driver(status: DriverStatus.available);
  }

  @override
  Future<Driver> endService(String driverId) async => _driver();
  @override
  Future<Driver> updateLocation({
    required String driverId,
    required double latitude,
    required double longitude,
    required int availableSeats,
    double? heading,
  }) async =>
      _driver(status: DriverStatus.available);
  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError();
}

class _Passengers implements PassengerRepository {
  @override
  Stream<List<PassengerRequest>> watchWaiting(String serviceId, {Direction? direction}) => const Stream.empty();
  @override
  Future<void> disposeWatch() async {}
  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError();
}

class _Reports implements DriverReportRepository {
  @override
  dynamic noSuchMethod(Invocation i) async {}
}

/// getCurrent is held open until released (or failed); the watch stream never
/// emits, so only the prepared fix can make Start ready.
class _Location extends LocationService {
  _Location({this.lastKnown});
  final LatLngPoint? lastKnown;
  int getCurrentCalls = 0;
  final _gate = Completer<LatLngPoint>();

  void release(LatLngPoint p) => _gate.complete(p);
  void fail() => _gate.completeError(Exception('no gps'));

  @override
  Future<bool> isServiceEnabled() async => true;
  @override
  Future<LocationPermissionUi> checkPermission() async => LocationPermissionUi.granted;
  @override
  Future<LocationPermissionUi> requestPermission() async => LocationPermissionUi.granted;
  @override
  Future<LatLngPoint?> getLastKnownFresh() async => lastKnown;
  @override
  Future<LatLngPoint> getCurrent() {
    getCurrentCalls++;
    return _gate.future;
  }

  @override
  Stream<LatLngPoint> watch({int intervalSeconds = 5, double distanceFilter = 0}) => const Stream.empty();
  @override
  Future<void> stop() async {}
}

class _Session extends SessionNotifier {
  @override
  SessionState build() => const SessionState(user: AppUser(id: 'u1', email: 'd@x.test'), loading: false);
}

Future<void> _pump() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<(ProviderContainer, _Location)> _open(_Location location) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    sessionProvider.overrideWith(_Session.new),
    driverRepositoryProvider.overrideWithValue(_Drivers()),
    passengerRepositoryProvider.overrideWithValue(_Passengers()),
    reportRepositoryProvider.overrideWithValue(_Reports()),
    locationServiceProvider.overrideWithValue(location),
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
  container.read(driverControllerProvider); // dashboard opens
  await _pump();
  return (container, location);
}

void main() {
  setUp(_posts.clear);
  const fix = LatLngPoint(31.902012, 35.202629);

  test('dashboard prepares a fix before Start is tapped; Start stays locating until it exists', () async {
    final (c, loc) = await _open(_Location());
    expect(loc.getCurrentCalls, 1, reason: 'acquisition began on open, not on tap');
    expect(c.read(driverControllerProvider).gpsReady, isFalse);
    expect(_posts, isEmpty);
  });

  test('a fresh fix enables Start, and Start reuses it without a new GPS request', () async {
    final (c, loc) = await _open(_Location());
    loc.release(fix);
    await _pump();
    expect(c.read(driverControllerProvider).gpsReady, isTrue);

    await c.read(driverControllerProvider.notifier).startService();

    expect(loc.getCurrentCalls, 1, reason: 'the tap must not call getCurrent again');
    expect(_posts, ['start 31.902012,35.202629']);
  });

  test('a fresh last-known position makes Start ready while the fresh fix is pending', () async {
    final (c, loc) = await _open(_Location(lastKnown: fix));
    expect(c.read(driverControllerProvider).gpsReady, isTrue);
    await c.read(driverControllerProvider.notifier).startService();
    expect(loc.getCurrentCalls, 1, reason: 'only the background warm-up request');
    expect(_posts, ['start 31.902012,35.202629']);
  });

  test('Start tapped with no fix waits on the SAME in-flight request, then sends', () async {
    final (c, loc) = await _open(_Location());
    final starting = c.read(driverControllerProvider.notifier).startService();
    await _pump();
    expect(_posts, isEmpty, reason: 'nothing is sent with no real location');
    expect(c.read(driverControllerProvider).loading, isTrue);
    expect(c.read(driverControllerProvider).gpsReady, isFalse, reason: 'UI shows the locating state');
    expect(loc.getCurrentCalls, 1, reason: 'no second OS request');

    loc.release(fix);
    await starting;
    expect(_posts, ['start 31.902012,35.202629']);
  });

  test('a failed fix invents no coordinate and re-offers Start', () async {
    final (c, loc) = await _open(_Location());
    loc.fail();
    await _pump();
    final s = c.read(driverControllerProvider);
    expect(s.gpsReady, isFalse);
    expect(s.gpsFailed, isTrue);
    expect(s.liveGps, isNull);
    expect(_posts, isEmpty);
  });
}
