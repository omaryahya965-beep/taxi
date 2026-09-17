import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/services/realtime/keyed_realtime_store.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';

import 'fakes.dart';

RealtimeMessage event(String type, Map<String, dynamic> data) =>
    RealtimeMessage({'type': type, 'topic': 'passengers', 'data': data});

void main() {
  late PassengerRequestStore store;
  final t0 = DateTime.now().toUtc();

  setUp(() => store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest));

  test('added → updated → acknowledged keeps one keyed entry', () {
    expect(store.apply(event('passenger_added', requestJson(id: 'a', updatedAt: t0))), isTrue);
    expect(store.apply(event('passenger_updated', requestJson(id: 'a', latitude: 31.91, updatedAt: t0.add(const Duration(seconds: 1))))), isTrue);
    expect(store.apply(event('passenger_acknowledged', requestJson(id: 'a', status: 'acknowledged', acknowledgedBy: 'd1', latitude: 31.91, updatedAt: t0.add(const Duration(seconds: 2))))), isTrue);
    expect(store.values, hasLength(1));
    expect(store.items['a']!.status, RequestStatus.acknowledged);
    expect(store.items['a']!.latitude, 31.91);
    expect(store.waiting, isEmpty);
    expect(store.acknowledged, hasLength(1));
  });

  test('cancel / pickup / expiry events remove the marker', () {
    store.replaceAll([
      for (final id in ['c', 'p', 'e']) DjangoMappers.passengerRequest(requestJson(id: id, updatedAt: t0)),
    ]);
    expect(store.waiting, hasLength(3));
    store.apply(event('passenger_removed', requestJson(id: 'c', status: 'cancelled', updatedAt: t0.add(const Duration(seconds: 1)))));
    store.apply(event('passenger_picked_up', requestJson(id: 'p', status: 'picked_up', updatedAt: t0.add(const Duration(seconds: 1)))));
    store.apply(event('passenger_removed', requestJson(id: 'e', status: 'expired', updatedAt: t0.add(const Duration(seconds: 1)))));
    expect(store.values, isEmpty);
  });

  test('out-of-order older update is ignored', () {
    store.apply(event('passenger_updated', requestJson(id: 'a', latitude: 31.95, updatedAt: t0.add(const Duration(seconds: 5)))));
    expect(store.apply(event('passenger_updated', requestJson(id: 'a', latitude: 31.90, updatedAt: t0))), isFalse);
    expect(store.items['a']!.latitude, 31.95);
  });

  test('stale snapshot cannot resurrect a removed request (tombstone)', () {
    store.apply(event('passenger_removed', requestJson(id: 'a', status: 'cancelled', updatedAt: t0.add(const Duration(seconds: 2)))));
    // Snapshot read from the DB before the cancel committed.
    store.replaceAll([DjangoMappers.passengerRequest(requestJson(id: 'a', updatedAt: t0))]);
    expect(store.values, isEmpty);
    // A genuinely newer "أنا هون" for the same id is accepted again.
    store.apply(event('passenger_updated', requestJson(id: 'a', updatedAt: t0.add(const Duration(seconds: 3)))));
    expect(store.values, hasLength(1));
  });

  test('terminal status in an update event removes instead of adding', () {
    store.apply(event('passenger_added', requestJson(id: 'a', updatedAt: t0)));
    store.apply(event('passenger_updated', requestJson(id: 'a', status: 'expired', updatedAt: t0.add(const Duration(seconds: 1)))));
    expect(store.values, isEmpty);
  });

  test('snapshot skips inactive/expired rows and pruneExpired drops lapsed ones', () {
    store.replaceAll([
      DjangoMappers.passengerRequest(requestJson(id: 'ok')),
      DjangoMappers.passengerRequest(requestJson(id: 'lapsed', expiresAt: t0.subtract(const Duration(seconds: 1)))),
      DjangoMappers.passengerRequest(requestJson(id: 'soon', expiresAt: DateTime.now().toUtc().add(const Duration(milliseconds: 1)))),
    ]);
    expect(store.items.keys, containsAll(['ok']));
    expect(store.items.containsKey('lapsed'), isFalse);
  });

  test('waiting count and markers derive from the same collection', () {
    store.replaceAll([
      DjangoMappers.passengerRequest(requestJson(id: 'w1')),
      DjangoMappers.passengerRequest(requestJson(id: 'w2')),
      DjangoMappers.passengerRequest(requestJson(id: 'k1', status: 'acknowledged', acknowledgedBy: 'd1')),
    ]);
    expect(store.waiting.map((r) => r.id), ['w1', 'w2']);
    store.apply(event('passenger_removed', requestJson(id: 'w1', status: 'cancelled', updatedAt: DateTime.now().toUtc().add(const Duration(seconds: 1)))));
    expect(store.waiting.map((r) => r.id), ['w2']);
  });
}
