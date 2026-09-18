// Proves the client-side half of "explicit actions update the map
// immediately": a single WebSocket delta is applied straight into keyed
// state (no full snapshot reload), and driver/passenger stores update or
// remove their marker the instant the event arrives. See
// docs/REALTIME.md and docs/ARCHITECTURE.md.
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/services/realtime/keyed_realtime_store.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';
import 'package:service_map/services/realtime/snapshot_delta_sync.dart';

import 'django/fakes.dart';

RealtimeMessage _event(String type, Map<String, dynamic> data) =>
    RealtimeMessage({'type': type, 'topic': 'passengers', 'data': data});

Map<String, dynamic> _driverJson(String id, {String status = 'online', double lat = 31.9, double lng = 35.2}) => {
      'id': id,
      'user_id': 'user-$id',
      'service_id': 'svc-1',
      'direction': 'a_to_b',
      'vehicle_number': id,
      'status': status,
      'available_seats': 4,
      'latitude': lat,
      'longitude': lng,
      'last_seen': DateTime.now().toUtc().toIso8601String(),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    };

void main() {
  group('PassengerRequestStore: immediate keyed updates', () {
    test('passenger_added immediately inserts the marker', () {
      final store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
      final changed = store.apply(_event('passenger_added', requestJson(id: 'p1')));
      expect(changed, isTrue);
      expect(store.items.containsKey('p1'), isTrue);
    });

    test('passenger_removed immediately drops the marker', () {
      final store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
      store.replaceAll([DjangoMappers.passengerRequest(requestJson(id: 'p1'))]);
      final changed = store.apply(_event('passenger_removed', {
        'id': 'p1',
        'status': 'cancelled',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }));
      expect(changed, isTrue);
      expect(store.items.containsKey('p1'), isFalse);
    });
  });

  group('DriverFleetStore: immediate keyed updates', () {
    test('driver_updated immediately inserts a new driver marker', () {
      final store = DriverFleetStore(fromJson: (j) => DjangoMappers.driver(j));
      final changed = store.apply(RealtimeMessage({
        'type': 'driver_updated',
        'topic': 'fleet',
        'data': _driverJson('d1'),
      }));
      expect(changed, isTrue);
      expect(store.values.single.id, 'd1');
    });

    test('driver_updated immediately moves an existing driver marker in place', () {
      final store = DriverFleetStore(fromJson: (j) => DjangoMappers.driver(j));
      store.replaceAll([DjangoMappers.driver(_driverJson('d1', lat: 31.9, lng: 35.2))]);

      final moved = DateTime.now().toUtc().add(const Duration(seconds: 1));
      store.apply(RealtimeMessage({
        'type': 'driver_updated',
        'topic': 'fleet',
        'data': _driverJson('d1', lat: 31.95, lng: 35.25)..['updated_at'] = moved.toIso8601String(),
      }));

      expect(store.values, hasLength(1), reason: 'the same driver id must update in place, not duplicate');
      expect(store.values.single.latitude, 31.95);
    });

    test('driver_removed immediately drops the marker', () {
      final store = DriverFleetStore(fromJson: (j) => DjangoMappers.driver(j));
      store.replaceAll([DjangoMappers.driver(_driverJson('d1'))]);

      final changed = store.apply(RealtimeMessage({
        'type': 'driver_removed',
        'topic': 'fleet',
        'data': {'id': 'd1'},
      }));

      expect(changed, isTrue);
      expect(store.values, isEmpty);
    });
  });

  group('SnapshotDeltaSync: a single delta never triggers a full snapshot reload', () {
    RealtimeWebSocketClient client(FakeRealtimeServer server) => RealtimeWebSocketClient(
          uri: Uri.parse('ws://api.test/ws/v1/realtime/'),
          connector: server.connect,
          credentials: ({bool forceRefresh = false}) async => const RealtimeCredentials(RealtimeScheme.bearer, 'tok'),
        );

    test('the initial "subscribed" frame loads one snapshot; further deltas apply directly', () async {
      final server = FakeRealtimeServer();
      final ws = client(server);
      var snapshotLoads = 0;
      final applied = <RealtimeMessage>[];

      final sync = SnapshotDeltaSync(
        client: ws,
        subscription: const RealtimeSubscription.passengers(),
        loadSnapshot: () async {
          snapshotLoads++;
        },
        applyEvent: (m) {
          applied.add(m);
          return true;
        },
        emit: () {},
      );
      sync.start();

      await eventually(() => snapshotLoads == 1);

      // Three unrelated deltas: none of them should trigger another snapshot load.
      server.event('passenger_added', 'passengers', {'id': 'p1'});
      server.event('passenger_updated', 'passengers', {'id': 'p1'});
      server.event('passenger_removed', 'passengers', {'id': 'p1'});
      await eventually(() => applied.length == 3);

      expect(snapshotLoads, 1, reason: 'deltas must apply directly to keyed state, never refetch the snapshot');
      await sync.stop();
      await ws.dispose();
    });
  });
}
