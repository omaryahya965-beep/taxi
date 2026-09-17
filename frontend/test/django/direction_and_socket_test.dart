import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/repositories/django/django_driver_repository.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/services/realtime/keyed_realtime_store.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';

import 'fakes.dart';

Map<String, dynamic> driverJson(String id, String direction) => {
      'id': id,
      'service_id': 'svc-1',
      'direction': direction,
      'vehicle_number': 'R-$id',
      'status': 'online',
      'available_seats': 4,
      'latitude': 31.9,
      'longitude': 35.2,
      'last_seen': DateTime.now().toUtc().toIso8601String(),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    };

void main() {
  test('changing direction unsubscribes the old fleet group and resyncs the new one', () async {
    final server = FakeRealtimeServer();
    final snapshotDirections = <String?>[];
    final backend = await testBackend(
      realtime: server,
      storedCredentials: {'session.role': 'guest', 'guest.token': 'g1.guest-1.s', 'guest.id': 'guest-1'},
      handler: (request) async {
        final direction = request.url.queryParameters['direction'];
        snapshotDirections.add(direction);
        return jsonResponse({
          'results': [driverJson('d-$direction', direction!)],
        });
      },
    );
    final repo = DjangoDriverRepository(backend);

    List<Driver> aToB = const [];
    repo.watchActiveForService('svc-1', direction: Direction.aToB).listen((l) => aToB = l, onError: (_) {});
    await eventually(() => aToB.length == 1);
    expect(aToB.single.id, 'd-a_to_b');

    List<Driver> bToA = const [];
    repo.watchActiveForService('svc-1', direction: Direction.bToA).listen(
          (l) => bToA = l,
          onError: (_) {},
        );
    await eventually(() => bToA.length == 1);
    expect(bToA.single.id, 'd-b_to_a');
    expect(snapshotDirections, ['a_to_b', 'b_to_a']);

    final sent = server.current.sent;
    final fleetFrames = sent.where((m) => m['topic'] == 'fleet').toList();
    expect(fleetFrames.map((m) => '${m['action']}:${m['direction'] ?? ''}'), [
      'subscribe:a_to_b',
      'unsubscribe:',
      'subscribe:b_to_a',
    ]);

    // Only one socket was ever opened for both directions.
    expect(server.sockets, hasLength(1));

    await repo.disposeWatch();
    await backend.closeRealtime();
  });

  test('minimal removal payload removes the marker and blocks stale resurrection', () {
    final store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
    final created = DateTime.now().toUtc();
    store.replaceAll([DjangoMappers.passengerRequest(requestJson(id: 'r1', updatedAt: created))]);

    final removed = store.apply(RealtimeMessage({
      'type': 'passenger_removed',
      'topic': 'passengers',
      'data': {
        'id': 'r1',
        'status': 'cancelled',
        'updated_at': created.add(const Duration(seconds: 1)).toIso8601String(),
      },
    }));
    expect(removed, isTrue);
    expect(store.values, isEmpty);

    store.replaceAll([DjangoMappers.passengerRequest(requestJson(id: 'r1', updatedAt: created))]);
    expect(store.values, isEmpty);
  });

  test('socket closes once nothing is subscribed and reopens on the next subscribe', () async {
    final server = FakeRealtimeServer();
    final ws = RealtimeWebSocketClient(
      uri: Uri.parse('ws://api.test/ws/v1/realtime/'),
      connector: server.connect,
      idleCloseDelay: const Duration(milliseconds: 50),
      credentials: ({bool forceRefresh = false}) async =>
          const RealtimeCredentials(RealtimeScheme.guest, 'tok'),
    );
    var subscribed = 0;
    ws.messages.where((m) => m.type == 'subscribed').listen((_) => subscribed++);

    ws.subscribe(const RealtimeSubscription.myRequests());
    await eventually(() => subscribed == 1);
    ws.unsubscribe('my_requests');
    await eventually(() => server.current.closed);
    expect(ws.status, RealtimeConnectionStatus.closed);

    ws.subscribe(const RealtimeSubscription.myRequests());
    await eventually(() => server.sockets.length == 2 && subscribed == 2);
    await ws.dispose();
  });
}
