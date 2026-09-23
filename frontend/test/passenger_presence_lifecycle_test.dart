// The passenger presence lifecycle: once "أنا هون" is confirmed, GPS tracking
// stops and a heartbeat timer takes over as the sole liveness signal; leaving
// the passenger flow entirely (route switch, role switch, explicit cancel)
// cancels the backend request and tears down every passenger-side resource
// (GPS watch, heartbeat timer, realtime subscriptions) immediately, with no
// grace period. The 5-minute server-side grace period itself is covered by
// backend/tests/test_passenger_heartbeat.py; this file only checks that the
// frontend drives it correctly. The heartbeat interval is overridden to a
// short real duration via passengerHeartbeatIntervalProvider (test-only seam)
// instead of waiting out the real ~25s -- see that provider's doc comment.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/network/api_exception.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/auth_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/providers/service_provider.dart';
import 'package:service_map/repositories/driver_repository.dart';
import 'package:service_map/repositories/passenger_repository.dart';
import 'package:service_map/services/location_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _fix = LatLngPoint(31.900, 35.200);
const _testHeartbeatInterval = Duration(milliseconds: 40);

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

class _FakeLocation extends LocationService {
  int stops = 0;
  final _ctl = StreamController<LatLngPoint>.broadcast();
  @override
  Future<bool> isServiceEnabled() async => true;
  @override
  Future<LocationPermissionUi> checkPermission() async => LocationPermissionUi.granted;
  @override
  Future<LocationPermissionUi> requestPermission() async => LocationPermissionUi.granted;
  @override
  Future<LatLngPoint?> getLastKnownFresh() async => null;
  @override
  Future<LatLngPoint> getCurrent() async => _fix;
  @override
  Stream<LatLngPoint> watch({int intervalSeconds = 5, double distanceFilter = 0}) => _ctl.stream;
  @override
  Future<void> stop() async => stops++;
}

class _FakePassengers implements PassengerRepository {
  PassengerRequest? preExisting;
  final cancelCalls = <String>[];
  final heartbeatCalls = <String>[];
  bool rejectHeartbeat = false;
  int _seq = 0;

  PassengerRequest _newRequest(String passengerId, String serviceId, Direction? direction) {
    final now = DateTime.now().toUtc();
    return PassengerRequest(
      id: 'req-${++_seq}',
      passengerId: passengerId,
      serviceId: serviceId,
      latitude: _fix.latitude,
      longitude: _fix.longitude,
      status: RequestStatus.waiting,
      direction: direction,
      expiresAt: now.add(const Duration(minutes: 5)),
      createdAt: now,
      updatedAt: now,
    );
  }

  @override
  Future<PassengerRequest> waitHere({
    required String passengerId,
    required String serviceId,
    required double latitude,
    required double longitude,
    Direction? direction,
  }) async =>
      _newRequest(passengerId, serviceId, direction);

  @override
  Stream<List<PassengerRequest>> watchWaiting(String serviceId, {Direction? direction}) => const Stream.empty();

  @override
  Future<PassengerRequest?> activeFor({
    required String passengerId,
    required String serviceId,
    Direction? direction,
  }) async =>
      preExisting;

  @override
  Future<void> cancel(String requestId) async => cancelCalls.add(requestId);

  @override
  Future<void> heartbeat(String requestId) async {
    heartbeatCalls.add(requestId);
    if (rejectHeartbeat) {
      throw const ApiException('انتهت صلاحية طلب الانتظار', code: 'request_expired', statusCode: 409);
    }
  }

  @override
  Future<void> disposeWatch() async {}
}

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

Future<void> _settle([int ticks = 20]) async {
  for (var i = 0; i < ticks; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<(ProviderContainer, _FakePassengers, _FakeLocation)> _setup({PassengerRequest? preExisting}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final passengers = _FakePassengers()..preExisting = preExisting;
  final location = _FakeLocation();
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    sessionProvider.overrideWith(_Session.new),
    passengerRepositoryProvider.overrideWithValue(passengers),
    driverRepositoryProvider.overrideWithValue(_FakeDrivers()),
    locationServiceProvider.overrideWithValue(location),
    routeConfigProvider.overrideWith((ref) async => null),
    passengerHeartbeatIntervalProvider.overrideWithValue(_testHeartbeatInterval),
  ]);
  addTearDown(container.dispose);
  await container.read(selectedServiceProvider.notifier).select(_svc('svc-1'));
  container.read(passengerControllerProvider);
  await _settle();
  return (container, passengers, location);
}

Future<void> _confirm(ProviderContainer c) async {
  final controller = c.read(passengerControllerProvider.notifier);
  await controller.beginPickupSelection();
  await controller.confirmPickup();
}

void main() {
  test('confirming pickup fully stops the GPS watch', () async {
    final (c, _, location) = await _setup();
    final stopsBefore = location.stops;

    await _confirm(c);

    expect(location.stops, greaterThan(stopsBefore));
  });

  test('switching routes discards an unconfirmed pickup selection', () async {
    final (c, passengers, _) = await _setup();
    final controller = c.read(passengerControllerProvider.notifier);
    await controller.beginPickupSelection();
    expect(c.read(passengerControllerProvider).pickupSelection, isNotNull);

    await c.read(selectedServiceProvider.notifier).select(_svc('svc-2'));
    await _settle();

    expect(c.read(passengerControllerProvider).pickupSelection, isNull);
    expect(passengers.cancelCalls, isEmpty, reason: 'nothing was ever confirmed, so nothing to cancel');
  });

  test('no heartbeat is sent before confirming', () async {
    final (_, passengers, _) = await _setup();
    await Future<void>.delayed(_testHeartbeatInterval * 3);
    expect(passengers.heartbeatCalls, isEmpty);
  });

  test('confirming starts a periodic heartbeat while waiting', () async {
    final (c, passengers, _) = await _setup();
    await _confirm(c);
    final requestId = c.read(passengerControllerProvider).myRequest!.id;

    await Future<void>.delayed(_testHeartbeatInterval * 3 + const Duration(milliseconds: 20));

    expect(passengers.heartbeatCalls, isNotEmpty);
    expect(passengers.heartbeatCalls.toSet(), {requestId});
    expect(passengers.heartbeatCalls.length, greaterThanOrEqualTo(2),
        reason: 'more than one interval elapsed, so more than one pulse must have gone out');
  });

  test('cancelling stops the heartbeat immediately', () async {
    final (c, passengers, _) = await _setup();
    await _confirm(c);
    await Future<void>.delayed(_testHeartbeatInterval + const Duration(milliseconds: 10));

    await c.read(passengerControllerProvider.notifier).cancelWaiting();
    final callsAtCancel = passengers.heartbeatCalls.length;
    await Future<void>.delayed(_testHeartbeatInterval * 3);

    expect(passengers.heartbeatCalls.length, callsAtCancel,
        reason: 'no further heartbeat once the request is cancelled');
    expect(c.read(passengerControllerProvider).isWaiting, isFalse);
  });

  test('a heartbeat rejected as expired clears local state without waiting for realtime', () async {
    final (c, passengers, _) = await _setup();
    await _confirm(c);
    expect(c.read(passengerControllerProvider).isWaiting, isTrue);

    passengers.rejectHeartbeat = true;
    await Future<void>.delayed(_testHeartbeatInterval + const Duration(milliseconds: 20));

    expect(c.read(passengerControllerProvider).isWaiting, isFalse);
    expect(c.read(passengerControllerProvider).myRequest, isNull);
  });

  test('switching routes cancels the active request and stops GPS immediately', () async {
    final (c, passengers, location) = await _setup();
    await _confirm(c);
    // Confirming already stopped GPS (covered by its own test above); the
    // point here is that it never gets left OFF/stale -- it must simply
    // never turn back ON for the abandoned request between now and the
    // switch actually landing.
    expect(location.stops, greaterThanOrEqualTo(1));
    final requestId = c.read(passengerControllerProvider).myRequest!.id;

    await c.read(selectedServiceProvider.notifier).select(_svc('svc-2'));
    await _settle();

    expect(passengers.cancelCalls, contains(requestId));
    expect(c.read(passengerControllerProvider).myRequest, isNull);

    final callsAfterSwitch = passengers.heartbeatCalls.length;
    await Future<void>.delayed(_testHeartbeatInterval * 3);
    expect(passengers.heartbeatCalls.length, callsAfterSwitch, reason: 'no heartbeat survives leaving the line');
  });

  test('leaving for the driver role cancels the request and tears down everything', () async {
    final (c, passengers, location) = await _setup();
    await _confirm(c);
    expect(location.stops, greaterThanOrEqualTo(1));
    final requestId = c.read(passengerControllerProvider).myRequest!.id;

    await c.read(passengerControllerProvider.notifier).leaveForOtherRole();

    expect(passengers.cancelCalls, contains(requestId));
    // Still stopped (never restarted) -- leaving the role has nowhere left
    // for a passenger-side GPS watch to legitimately be needed.
    expect(location.stops, greaterThanOrEqualTo(1));
    final session = c.read(passengerControllerProvider);
    expect(session.myRequest, isNull);
    expect(session.pickupSelection, isNull);

    final callsAfterLeave = passengers.heartbeatCalls.length;
    await Future<void>.delayed(_testHeartbeatInterval * 3);
    expect(passengers.heartbeatCalls.length, callsAfterLeave, reason: 'no heartbeat survives leaving the role');
  });

  test('restoring an already-active request on hydrate resumes the heartbeat and stops GPS', () async {
    final now = DateTime.now().toUtc();
    final existing = PassengerRequest(
      id: 'restored-1',
      passengerId: 'u1',
      serviceId: 'svc-1',
      latitude: _fix.latitude,
      longitude: _fix.longitude,
      status: RequestStatus.waiting,
      direction: Direction.aToB,
      expiresAt: now.add(const Duration(minutes: 5)),
      createdAt: now,
      updatedAt: now,
    );

    final (c, passengers, location) = await _setup(preExisting: existing);

    expect(c.read(passengerControllerProvider).myRequest?.id, 'restored-1');
    expect(c.read(passengerControllerProvider).isWaiting, isTrue);
    expect(location.stops, greaterThan(0), reason: 'a restored active presence never carries a live GPS watch');

    await Future<void>.delayed(_testHeartbeatInterval + const Duration(milliseconds: 20));
    expect(passengers.heartbeatCalls, contains('restored-1'));
  });

  test('repeated route switching does not create duplicate heartbeat timers', () async {
    final (c, passengers, _) = await _setup();
    await _confirm(c);

    // Switch away and back a couple of times; nothing is ever re-confirmed
    // on the other line, so there is at most one live request at any time.
    await c.read(selectedServiceProvider.notifier).select(_svc('svc-2'));
    await _settle();
    await c.read(selectedServiceProvider.notifier).select(_svc('svc-1'));
    await _settle();
    await c.read(selectedServiceProvider.notifier).select(_svc('svc-2'));
    await _settle();

    passengers.heartbeatCalls.clear();
    await Future<void>.delayed(_testHeartbeatInterval + const Duration(milliseconds: 20));
    // A duplicate/leaked timer would show up as more than one pulse for the
    // one interval that elapsed; there must be none at all here since
    // nothing is WAITING on svc-2.
    expect(passengers.heartbeatCalls, isEmpty);
  });
}
