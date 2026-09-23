// Architectural guards for the explicit-action latency path (see
// docs/REALTIME.md "Latency"): start-service reuses the latest fresh GPS fix
// instead of waiting for a new one and sends ONE request; end-service sends
// its request first, needs no GPS, and defers the GPS teardown and the
// informational shift report until after the server has answered. No timing
// assertions -- only the order/absence of calls that determine latency.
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

final _calls = <String>[];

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

class _FakeDrivers implements DriverRepository {
  final endGate = Completer<void>();
  bool holdEnd = false;

  @override
  Future<Driver?> getByUserAndService({required String userId, required String serviceId}) async => _driver();

  @override
  Future<Driver> startService({
    required Driver driver,
    required double latitude,
    required double longitude,
    Direction? direction,
  }) async {
    _calls.add('POST start-service $latitude,$longitude');
    return _driver(status: DriverStatus.available);
  }

  @override
  Future<Driver> endService(String driverId) async {
    _calls.add('POST end-service');
    if (holdEnd) await endGate.future;
    return _driver();
  }

  @override
  Future<Driver> updateLocation({
    required String driverId,
    required double latitude,
    required double longitude,
    required int availableSeats,
    double? heading,
  }) async {
    _calls.add('POST location');
    return _driver(status: DriverStatus.available);
  }

  @override
  Future<PassengerRequest> approachPassenger(String requestId) => throw UnimplementedError();
  @override
  Future<PassengerRequest> cancelApproach(String requestId) => throw UnimplementedError();
  @override
  Stream<List<Driver>> watchActiveForService(String serviceId, {Direction? direction}) => const Stream.empty();
  @override
  Future<Driver> upsertSetup({
    required String userId,
    required String serviceId,
    required String vehicleNumber,
    required int seats,
  }) =>
      throw UnimplementedError();
  @override
  Future<Driver> updateDirection({required String driverId, required Direction direction}) =>
      throw UnimplementedError();
  @override
  Future<Driver> updateSeats({required String driverId, required int seats}) => throw UnimplementedError();
  @override
  Future<void> disposeWatch() async {}
}

class _FakePassengers implements PassengerRepository {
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
  Future<PassengerRequest> waitHere({
    required String passengerId,
    required String serviceId,
    required double latitude,
    required double longitude,
    Direction? direction,
  }) =>
      throw UnimplementedError();
  @override
  Future<void> cancel(String requestId) async {}
  @override
  Future<void> heartbeat(String requestId) async {}
  @override
  Future<void> disposeWatch() async {}
}

class _FakeReports implements DriverReportRepository {
  @override
  Future<void> create({
    required String driverId,
    required String serviceId,
    required ReportType type,
    double? latitude,
    double? longitude,
  }) async {
    _calls.add('POST report');
  }
}

/// Counts real OS-fix requests; the watch stream emits one fix immediately.
class _CountingLocation extends LocationService {
  int getCurrentCalls = 0;

  @override
  Future<bool> isServiceEnabled() async => true;
  @override
  Future<LocationPermissionUi> checkPermission() async => LocationPermissionUi.granted;
  @override
  Future<LocationPermissionUi> requestPermission() async => LocationPermissionUi.granted;

  @override
  Future<LatLngPoint> getCurrent() async {
    getCurrentCalls++;
    _calls.add('getCurrent');
    return const LatLngPoint(31.902012, 35.202629);
  }

  @override
  Stream<LatLngPoint> watch({int intervalSeconds = 5, double distanceFilter = 0}) =>
      Stream<LatLngPoint>.multi((c) => c.add(const LatLngPoint(31.903, 35.203)));

  @override
  Future<void> stop() async {
    _calls.add('gps-stop');
  }
}

class _Session extends SessionNotifier {
  @override
  SessionState build() => const SessionState(user: AppUser(id: 'u1', email: 'd@x.test'), loading: false);
}

Future<(ProviderContainer, _FakeDrivers, _CountingLocation)> _setup() async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final drivers = _FakeDrivers();
  final location = _CountingLocation();
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    sessionProvider.overrideWith(_Session.new),
    driverRepositoryProvider.overrideWithValue(drivers),
    passengerRepositoryProvider.overrideWithValue(_FakePassengers()),
    reportRepositoryProvider.overrideWithValue(_FakeReports()),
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
  container.read(driverControllerProvider); // build -> hydrate
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  _calls.clear();
  return (container, drivers, location);
}

void main() {
  setUp(_calls.clear);

  test('start-service reuses the fresh GPS fix: no new fix request, one POST', () async {
    final (container, _, location) = await _setup();
    final callsBefore = location.getCurrentCalls;
    final controller = container.read(driverControllerProvider.notifier);
    expect(container.read(driverControllerProvider).permission, LocationPermissionUi.granted);

    await controller.startService();

    expect(location.getCurrentCalls, callsBefore, reason: 'a fresh fix already exists; the tap must not wait for another');
    expect(_calls.where((c) => c.startsWith('POST')).toList(), hasLength(1));
    expect(_calls.first, startsWith('POST start-service'), reason: 'the request is the first thing that happens');
    expect(container.read(driverControllerProvider).tracking, isTrue);
    // The marker needs no later heartbeat: nothing else was posted.
    expect(_calls.contains('POST location'), isFalse);
  });

  test('end-service: request first, no GPS, no report in front of it', () async {
    final (container, drivers, location) = await _setup();
    final controller = container.read(driverControllerProvider.notifier);
    await controller.startService();
    _calls.clear();
    final getCurrentBefore = location.getCurrentCalls;

    drivers.holdEnd = true;
    final ending = controller.endService();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // The server has not answered yet: the end request is out, and nothing
    // (GPS teardown, report, fix) has happened ahead of or around it.
    expect(_calls, ['POST end-service']);
    drivers.endGate.complete();
    await ending;

    expect(location.getCurrentCalls, getCurrentBefore, reason: 'ending never needs a GPS fix');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(_calls.first, 'POST end-service');
    expect(_calls, contains('POST report'), reason: 'still done -- after confirmation');
    expect(_calls, isNot(contains('gps-stop')), reason: 'ending a shift keeps the device location ready');
    expect(container.read(driverControllerProvider).tracking, isFalse);
  });
}
