import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/repositories/django/django_passenger_repository.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';

import 'fakes.dart';

void main() {
  group('RealtimeWebSocketClient', () {
    RealtimeWebSocketClient client(
      FakeRealtimeServer server, {
      List<bool>? forceRefreshCalls,
      String Function(bool force)? token,
    }) {
      return RealtimeWebSocketClient(
        uri: Uri.parse('ws://api.test/ws/v1/realtime/'),
        connector: server.connect,
        random: Random(7),
        initialBackoff: const Duration(milliseconds: 20),
        maxBackoff: const Duration(milliseconds: 160),
        credentials: ({bool forceRefresh = false}) async {
          forceRefreshCalls?.add(forceRefresh);
          return RealtimeCredentials(RealtimeScheme.bearer, token?.call(forceRefresh) ?? 'tok');
        },
      );
    }

    test('authenticates first, then subscribes; resubscribes after reconnect', () async {
      final server = FakeRealtimeServer();
      final ws = client(server);
      final subscribed = <String>[];
      ws.messages.where((m) => m.type == 'subscribed').listen((m) => subscribed.add(m.topic!));

      ws.subscribe(const RealtimeSubscription.passengers());
      await eventually(() => subscribed.length == 1);
      expect(server.current.sent.first['action'], 'auth');
      expect(server.current.sent[1], {'action': 'subscribe', 'topic': 'passengers'});

      await server.current.drop(1006);
      await eventually(() => server.sockets.length == 2 && subscribed.length == 2);
      expect(server.sockets[1].sent.map((m) => m['action']), ['auth', 'subscribe']);
      await ws.dispose();
    });

    test('backoff grows exponentially with jitter and is capped', () {
      final ws = client(FakeRealtimeServer());
      for (var attempt = 0; attempt < 8; attempt++) {
        final capped = min(20 * pow(2, attempt), 160).toDouble();
        final delay = ws.nextBackoff(attempt).inMilliseconds;
        expect(delay, inInclusiveRange((capped / 2).floor(), capped.ceil()));
      }
    });

    test('4401 close forces a credential refresh before reconnecting', () async {
      final server = FakeRealtimeServer()..rejectTokens = {'expired'};
      final calls = <bool>[];
      final ws = client(server, forceRefreshCalls: calls, token: (force) => force ? 'fresh' : 'expired');
      var authed = false;
      ws.messages.where((m) => m.type == 'auth_ok').listen((_) => authed = true);

      ws.subscribe(const RealtimeSubscription.myRequests());
      await eventually(() => authed);
      expect(server.authTokens, ['expired', 'fresh']);
      expect(calls, [false, true]);
      await ws.dispose();
    });

    test('server revocation triggers an automatic resubscribe', () async {
      final server = FakeRealtimeServer();
      final ws = client(server);
      final subscribed = <RealtimeMessage>[];
      ws.messages.where((m) => m.type == 'subscribed').listen(subscribed.add);
      ws.subscribe(const RealtimeSubscription.passengers());
      await eventually(() => subscribed.length == 1);

      server.current.push({'type': 'subscription_revoked', 'topic': 'passengers', 'reason': 'partition_changed'});
      await eventually(() => subscribed.length == 2);
      expect(server.subscriptions, ['passengers', 'passengers']);
      await ws.dispose();
    });
  });

  group('driver snapshot + deltas via DjangoPassengerRepository', () {
    test('snapshot, live add/remove, reconnect resync, off-shift denial', () async {
      final server = FakeRealtimeServer();
      var snapshot = <Map<String, dynamic>>[requestJson(id: 'r1')];
      var snapshotCalls = 0;
      final backend = await testBackend(
        realtime: server,
        storedCredentials: driverCredentials(),
        handler: (request) async {
          expect(request.url.path, '/api/v1/driver/passengers/');
          expect(request.headers['Authorization'], 'Bearer access-1');
          snapshotCalls++;
          return jsonResponse({'results': snapshot, 'partition': {'service_id': 'svc-1', 'direction': 'a_to_b'}});
        },
      );
      final repo = DjangoPassengerRepository(backend);
      List<PassengerRequest> latest = const [];
      repo.watchWaiting('svc-1').listen((list) => latest = list, onError: (_) {});

      // 1. authoritative snapshot after `subscribed`
      await eventually(() => latest.length == 1);
      expect(snapshotCalls, 1);

      // 2. deltas: add, then passenger cancels → server broadcast removes it
      server.event('passenger_added', 'passengers', requestJson(id: 'r2'));
      await eventually(() => latest.map((r) => r.id).toSet().containsAll({'r1', 'r2'}));
      expect(snapshotCalls, 1, reason: 'deltas must not refetch the list');
      server.event(
        'passenger_removed',
        'passengers',
        requestJson(id: 'r1', status: 'cancelled', updatedAt: DateTime.now().toUtc().add(const Duration(seconds: 1))),
        reason: 'cancelled',
      );
      await eventually(() => latest.map((r) => r.id).toList().toString() == '[r2]');

      // 3. disconnect; while offline r2 is picked up and r3 appears.
      snapshot = [requestJson(id: 'r3')];
      await server.current.drop(1006);
      await eventually(() => snapshotCalls == 2, timeout: const Duration(seconds: 6));
      await eventually(() => latest.map((r) => r.id).toList().toString() == '[r3]');

      // 4. driver ends service → server revokes → resubscribe is denied → list empties
      server.denyTopics = {'passengers': 'driver_not_active'};
      server.current.push({'type': 'subscription_revoked', 'topic': 'passengers', 'reason': 'service_ended'});
      await eventually(() => latest.isEmpty);

      await repo.disposeWatch();
      await backend.closeRealtime();
    });

    test('events for another topic or passenger scope are ignored', () async {
      final server = FakeRealtimeServer();
      final backend = await testBackend(
        realtime: server,
        storedCredentials: {'session.role': 'guest', 'guest.token': 'g1.guest-1.s', 'guest.id': 'guest-1'},
        handler: (request) async => jsonResponse({'request': requestJson(id: 'mine', passengerId: 'guest-1')}),
      );
      final repo = DjangoPassengerRepository(backend);
      final emissions = <List<PassengerRequest>>[];
      repo.watchWaiting('svc-1', direction: null).listen(emissions.add, onError: (_) {});
      await eventually(() => emissions.isNotEmpty && emissions.last.length == 1);
      expect(server.current.sent.first['scheme'], 'guest');

      emissions.clear();
      server.event('passenger_added', 'fleet', requestJson(id: 'other-topic'));
      server.event('passenger_added', 'my_requests', requestJson(id: 'other-service', serviceId: 'svc-2'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(emissions, isEmpty);

      server.event(
        'passenger_acknowledged',
        'my_requests',
        requestJson(id: 'mine', status: 'acknowledged', acknowledgedBy: 'd1', passengerId: 'guest-1', updatedAt: DateTime.now().toUtc().add(const Duration(seconds: 1))),
      );
      await eventually(() => emissions.isNotEmpty && emissions.last.single.acknowledgedBy == 'd1');
      await repo.disposeWatch();
      await backend.closeRealtime();
    });
  });
}
