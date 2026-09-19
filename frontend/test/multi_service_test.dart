import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/auth_provider.dart';
import 'package:service_map/providers/service_provider.dart';
import 'package:service_map/repositories/django/django_driver_repository.dart';
import 'package:service_map/repositories/django/django_passenger_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'django/fakes.dart';

Map<String, dynamic> _driverJson(String id, String serviceId) => {
      'id': id,
      'service_id': serviceId,
      'direction': 'a_to_b',
      'vehicle_number': 'R-$id',
      'status': 'online',
      'available_seats': 4,
      'latitude': 31.9,
      'longitude': 35.2,
      'last_seen': DateTime.now().toUtc().toIso8601String(),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    };

ServiceRoute _route(String id, String nameAr, String toAreaAr) => ServiceRoute(
      id: id,
      name: id,
      nameAr: nameAr,
      fromArea: 'Ramallah',
      fromAreaAr: 'رام الله',
      toArea: toAreaAr,
      toAreaAr: toAreaAr,
      isActive: true,
    );

void main() {
  group('lines are isolated from each other', () {
    test('switching line leaves the old fleet partition and never mixes drivers',
        () async {
      final server = FakeRealtimeServer();
      final backend = await testBackend(
        realtime: server,
        storedCredentials: {
          'session.role': 'guest',
          'guest.token': 'g1.guest-1.s',
          'guest.id': 'guest-1',
        },
        handler: (request) async {
          // /api/v1/services/<service id>/drivers/
          final segments =
              request.url.pathSegments.where((s) => s.isNotEmpty).toList();
          final serviceId = segments[segments.indexOf('drivers') - 1];
          return jsonResponse({
            'results': [_driverJson('d-$serviceId', serviceId)],
          });
        },
      );
      final repo = DjangoDriverRepository(backend);

      List<Driver> first = const [];
      repo
          .watchActiveForService('svc-tira', direction: Direction.aToB)
          .listen((l) => first = l, onError: (_) {});
      await eventually(() => first.length == 1);
      expect(first.single.serviceId, 'svc-tira');

      // The passenger picks the other line: the fleet watch is replaced.
      List<Driver> second = const [];
      repo
          .watchActiveForService('svc-batn', direction: Direction.aToB)
          .listen((l) => second = l, onError: (_) {});
      await eventually(() => second.length == 1);
      expect(second.single.serviceId, 'svc-batn');
      // Nothing from the previous line survives into the new list.
      expect(second.any((d) => d.serviceId == 'svc-tira'), isFalse);

      final fleetFrames =
          server.current.sent.where((m) => m['topic'] == 'fleet').toList();
      expect(
        fleetFrames.map((m) => '${m['action']}:${m['service_id'] ?? ''}'),
        ['subscribe:svc-tira', 'unsubscribe:', 'subscribe:svc-batn'],
      );

      await repo.disposeWatch();
      await backend.closeRealtime();
    });

    test('a passenger event from another line is ignored', () async {
      final server = FakeRealtimeServer();
      final backend = await testBackend(
        realtime: server,
        storedCredentials: {
          'session.role': 'guest',
          'guest.token': 'g1.guest-1.s',
          'guest.id': 'guest-1',
        },
        handler: (request) async => jsonResponse({'results': <Object>[]}),
      );
      final repo = DjangoPassengerRepository(backend);

      var latest = <PassengerRequest>[];
      repo
          .watchWaiting('svc-batn', direction: Direction.aToB)
          .listen((l) => latest = l, onError: (_) {});
      await eventually(() => server.subscriptions.isNotEmpty);

      server.event(
        'passenger_added',
        'my_requests',
        requestJson(id: 'other-line', serviceId: 'svc-tira'),
      );
      server.event(
        'passenger_added',
        'my_requests',
        requestJson(id: 'this-line', serviceId: 'svc-batn'),
      );

      await eventually(() => latest.any((r) => r.id == 'this-line'));
      expect(latest.map((r) => r.id), ['this-line']);

      await repo.disposeWatch();
      await backend.closeRealtime();
    });
  });

  group('driver shift follows the selected line', () {
    test('start-service posts the selected line, not the stored one', () async {
      final bodies = <Map<String, dynamic>>[];
      final backend = await testBackend(
        storedCredentials: driverCredentials(),
        handler: (request) async {
          if (request.url.path.endsWith('/start-service/')) {
            bodies.add(
                Map<String, dynamic>.from(jsonDecode(request.body) as Map));
            return jsonResponse(_driverJson('drv-1', 'svc-batn'));
          }
          return jsonResponse(_driverJson('drv-1', 'svc-tira'));
        },
      );
      final repo = DjangoDriverRepository(backend);

      // The driver record still carries the line of their previous shift...
      final stored = await repo.getByUserAndService(
        userId: 'user-1',
        serviceId: 'svc-tira',
      );
      expect(stored!.serviceId, 'svc-tira');

      // ...but they have since selected the other line.
      await repo.getByUserAndService(userId: 'user-1', serviceId: 'svc-batn');
      await repo.startService(
        driver: stored,
        latitude: 31.9,
        longitude: 35.2,
        direction: Direction.aToB,
      );

      expect(bodies.single['service_id'], 'svc-batn');
    });
  });

  group('selecting a line', () {
    late ProviderContainer container;

    setUp(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      container = ProviderContainer(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      );
      addTearDown(container.dispose);
    });

    test('a single open line is pre-selected, several are not', () async {
      final tira = _route('svc-tira', 'رام الله - خربة الطيرة', 'خربة الطيرة');
      final batn = _route('svc-batn', 'رام الله - بطن الهوى', 'بطن الهوى');
      final notifier = container.read(selectedServiceProvider.notifier);

      // With a real choice to make, nothing is guessed: the app stays on the
      // selection screen until the passenger/driver picks a line.
      await notifier.loadSaved([tira, batn]);
      expect(container.read(selectedServiceProvider), isNull);

      await notifier.loadSaved([tira]);
      expect(container.read(selectedServiceProvider)?.id, 'svc-tira');
    });

    test('the chosen direction travels with the line', () async {
      final batn = _route('svc-batn', 'رام الله - بطن الهوى', 'بطن الهوى');
      final notifier = container.read(selectedServiceProvider.notifier);

      await notifier.select(batn, direction: Direction.bToA);
      expect(notifier.chosenDirection, Direction.bToA);

      // Clearing sends the app back to the selection screen.
      notifier.clear();
      expect(container.read(selectedServiceProvider), isNull);
      expect(notifier.lastSelectedId, 'svc-batn');
    });

    test('line labels come from the Service record, never from a special case',
        () {
      final batn = _route('svc-batn', 'رام الله - بطن الهوى', 'بطن الهوى');
      expect(batn.displayNameAr, 'رام الله - بطن الهوى');
      expect(batn.displayToAreaAr, 'بطن الهوى');

      final tira = _route('svc-tira', 'رام الله - خربة الطيرة', 'خربة الطيرة');
      expect(tira.displayNameAr, 'رام الله - خربة الطيرة');
      expect(tira.displayToAreaAr, 'خربة الطيرة');
    });
  });
}
