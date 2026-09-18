import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:service_map/repositories/django/django_driver_repository.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';

import '../django/fakes.dart';

/// An offer made while a driver's socket was down is never replayed as an
/// event. Unless the offer stream re-reads the authoritative snapshot on every
/// (re)subscribe, that driver silently never learns they were chosen -- the
/// offer then just times out and dispatch moves on, which looks exactly like
/// "dispatch is broken" from the driver's seat.
Map<String, dynamic> offerBody({required String offerId, required String requestId}) => {
      'offer': {
        'id': offerId,
        'request_id': requestId,
        'rank': 1,
        'eta_seconds': 190,
        'distance_m': 1658,
        'ranking_source': 'osrm_table',
        'status': 'pending',
        'offered_at': DateTime.now().toUtc().toIso8601String(),
        'expires_at': DateTime.now().toUtc().add(const Duration(seconds: 15)).toIso8601String(),
      },
      'request': requestJson(id: requestId, latitude: 31.9046517, longitude: 35.19068),
    };

void main() {
  test('a (re)subscribe re-reads the offer snapshot, recovering a missed offer', () async {
    final server = FakeRealtimeServer();
    var offerCalls = 0;
    // First read: nothing offered yet. Any later read: an offer now exists,
    // as if it had been created while this driver's socket was down.
    final backend = await testBackend(
      realtime: server,
      storedCredentials: driverCredentials(),
      handler: (http.Request request) async {
        if (request.url.path.contains('/driver/offer/')) {
          offerCalls++;
          if (offerCalls == 1) {
            return jsonResponse({'offer': null, 'request': null});
          }
          return jsonResponse(offerBody(offerId: 'offer-1', requestId: 'req-1'));
        }
        return jsonResponse({'results': <Object>[]});
      },
    );

    final repo = DjangoDriverRepository(backend);
    final seen = <String?>[];
    final sub = repo.watchOffer().listen((offer) => seen.add(offer?.id));

    // The initial snapshot runs and finds nothing.
    await pumpEventQueue();
    expect(offerCalls, greaterThanOrEqualTo(1));
    expect(seen.whereType<String>(), isEmpty);

    // The socket (re)subscribes -- the cue that events may have been missed.
    backend.driverRealtime().subscribe(const RealtimeSubscription.passengers());
    await pumpEventQueue();
    server.current.push({'type': 'subscribed', 'topic': 'passengers'});
    await pumpEventQueue();

    expect(offerCalls, greaterThanOrEqualTo(2), reason: 'a resubscribe must re-read the offer');
    expect(seen.last, 'offer-1', reason: 'the offer missed while disconnected must be recovered');

    await sub.cancel();
    await repo.disposeWatch();
  });

  test('a live passenger_offer event still publishes without waiting for a snapshot', () async {
    final server = FakeRealtimeServer();
    final backend = await testBackend(
      realtime: server,
      storedCredentials: driverCredentials(),
      handler: (http.Request request) async {
        if (request.url.path.contains('/driver/offer/')) {
          return jsonResponse({'offer': null, 'request': null});
        }
        return jsonResponse({'results': <Object>[]});
      },
    );

    final repo = DjangoDriverRepository(backend);
    final seen = <String?>[];
    final sub = repo.watchOffer().listen((offer) => seen.add(offer?.id));
    backend.driverRealtime().subscribe(const RealtimeSubscription.passengers());
    await pumpEventQueue();

    server.current.push({
      'type': 'passenger_offer',
      'topic': 'passengers',
      'data': {
        'offer_id': 'offer-live',
        'request_id': 'req-1',
        'rank': 1,
        'eta_seconds': 120,
        'distance_m': 650,
        'ranking_source': 'osrm_table',
        'expires_at': DateTime.now().toUtc().add(const Duration(seconds: 15)).toIso8601String(),
        'request': requestJson(id: 'req-1', latitude: 31.9046517, longitude: 35.19068),
      },
    });
    await pumpEventQueue();

    expect(seen.last, 'offer-live');

    await sub.cancel();
    await repo.disposeWatch();
  });
}
