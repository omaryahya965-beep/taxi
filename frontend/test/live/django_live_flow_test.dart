// Runs the real Flutter data layer against a running Django backend.
// Skipped unless LIVE_API_BASE_URL is set:
//
//   set LIVE_API_BASE_URL=http://localhost:8000
//   set LIVE_DRIVER_EMAIL=driver1@example.com
//   set LIVE_DRIVER_PASSWORD=...
//   flutter test test/live
@Tags(['live'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:service_map/core/network/api_client.dart';
import 'package:service_map/core/network/api_exception.dart';
import 'package:service_map/core/network/auth_session_manager.dart';
import 'package:service_map/core/network/secure_store.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/repositories/django/django_auth_repository.dart';
import 'package:service_map/repositories/django/django_backend.dart';
import 'package:service_map/repositories/django/django_driver_repository.dart';
import 'package:service_map/repositories/django/django_passenger_repository.dart';

final _base = Platform.environment['LIVE_API_BASE_URL'];

Future<DjangoBackend> _backend() async {
  final client = http.Client();
  final session = AuthSessionManager(baseUrl: _base!, httpClient: client, store: InMemorySecureStore());
  await session.restore();
  final api = Uri.parse(_base!);
  return DjangoBackend(
    session: session,
    client: ApiClient(baseUrl: _base!, httpClient: client, session: session),
    realtimeUri: api.replace(scheme: api.scheme == 'https' ? 'wss' : 'ws', path: '/ws/v1/realtime/'),
  );
}

Future<void> _until(bool Function() condition, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 8));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting for: $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  test(
    'passenger ↔ driver flow through Flutter repositories against live Django',
    () async {
      final driverBackend = await _backend();
      final passengerBackend = await _backend();
      final driverAuth = DjangoAuthRepository(driverBackend);
      await driverAuth.signIn(
        email: Platform.environment['LIVE_DRIVER_EMAIL']!,
        password: Platform.environment['LIVE_DRIVER_PASSWORD']!,
      );
      final services = await DjangoServiceRepository(driverBackend).listActive();
      final service = services.first;
      final config = await DjangoServiceRepository(driverBackend).getRouteConfig(service.id);
      expect(config, isNotNull);

      final drivers = DjangoDriverRepository(driverBackend);
      var me = await drivers.getByUserAndService(userId: '', serviceId: service.id);
      me = await drivers.startService(driver: me!, latitude: 31.9038, longitude: 35.2034, direction: Direction.aToB);
      expect(me.status, isNot(DriverStatus.offline));

      // Driver: snapshot + deltas
      final driverPassengers = DjangoPassengerRepository(driverBackend);
      List<PassengerRequest> driverView = const [];
      driverPassengers.watchWaiting(service.id).listen((l) => driverView = l, onError: (_) {});

      // Passenger: invisible guest session + own request stream + fleet stream
      await DjangoAuthRepository(passengerBackend).signInAnonymously();
      final passengerRepo = DjangoPassengerRepository(passengerBackend);
      List<PassengerRequest> mine = const [];
      passengerRepo.watchWaiting(service.id, direction: Direction.aToB).listen((l) => mine = l, onError: (_) {});
      List<Driver> fleet = const [];
      DjangoDriverRepository(passengerBackend)
          .watchActiveForService(service.id, direction: Direction.aToB)
          .listen((l) => fleet = l, onError: (_) {});
      await _until(() => fleet.any((d) => d.id == me!.id), 'passenger sees active driver');

      final before = driverView.length;
      final req = await passengerRepo.waitHere(
        passengerId: passengerBackend.session.guestId!,
        serviceId: service.id,
        latitude: 31.9051234567891,
        longitude: 35.1981234567891,
        direction: Direction.aToB,
      );
      await _until(() => driverView.any((r) => r.id == req.id), 'driver sees new passenger');
      expect(driverView.length, before + 1);
      expect(driverView.firstWhere((r) => r.id == req.id).latitude, 31.9051234567891);

      await drivers.acknowledgePassenger(req.id);
      await _until(
        () => mine.any((r) => r.id == req.id && r.status == RequestStatus.acknowledged),
        'passenger sees acknowledgement',
      );

      await drivers.pickupPassenger(req.id);
      await _until(() => driverView.every((r) => r.id != req.id), 'pickup removes marker');
      await _until(() => mine.every((r) => r.id != req.id), 'pickup clears passenger request');

      final req2 = await passengerRepo.waitHere(
        passengerId: passengerBackend.session.guestId!,
        serviceId: service.id,
        latitude: 31.905,
        longitude: 35.198,
        direction: Direction.aToB,
      );
      await _until(() => driverView.any((r) => r.id == req2.id), 'driver sees second request');
      await passengerRepo.cancel(req2.id);
      await _until(() => driverView.every((r) => r.id != req2.id), 'cancel removes marker via server broadcast');

      await expectLater(
        drivers.acknowledgePassenger(req2.id),
        throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', 409)),
      );

      await drivers.endService(me.id);
      await _until(() => driverView.isEmpty || driverView.every((r) => r.id != req2.id), 'end service');
      await driverPassengers.disposeWatch();
      await passengerRepo.disposeWatch();
      await driverBackend.closeRealtime();
      await passengerBackend.closeRealtime();
    },
    skip: _base == null ? 'set LIVE_API_BASE_URL to run against a live backend' : false,
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
