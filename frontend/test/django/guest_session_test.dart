import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/network/api_client.dart';
import 'package:service_map/core/network/auth_session_manager.dart';
import 'package:service_map/core/network/secure_store.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/repositories/django/django_auth_repository.dart';
import 'package:service_map/repositories/django/django_passenger_repository.dart';

import 'fakes.dart';

void main() {
  group('guest passenger session', () {
    test('first launch creates a session and persists token + installation id', () async {
      Map<String, dynamic>? sentBody;
      final backend = await testBackend(handler: (request) async {
        sentBody = jsonDecode(request.body) as Map<String, dynamic>;
        return jsonResponse({'guest_id': 'guest-1', 'guest_token': 'g1.guest-1.secret', 'created': true}, 201);
      });
      final auth = DjangoAuthRepository(backend);

      await auth.signInAnonymously();

      expect(sentBody!['installation_id'], '00000000-0000-4000-8000-000000000001');
      expect(sentBody!['guest_token'], isNull);
      expect(auth.currentUser!.id, 'guest-1');
      expect(auth.currentUser!.isAnonymous, isTrue);
      expect(await backend.session.store.read('guest.token'), 'g1.guest-1.secret');
    });

    test('restart restores the same guest identity and its active request', () async {
      final store = InMemorySecureStore({
        'session.role': 'guest',
        'guest.installation_id': 'inst-1',
        'guest.token': 'g1.guest-1.secret',
        'guest.id': 'guest-1',
      });
      final requests = <String>[];
      final backend = await testBackend(
        storedCredentials: store.values,
        handler: (request) async {
          requests.add('${request.method} ${request.url.path}');
          if (request.url.path == '/api/v1/passenger/session/') {
            final body = jsonDecode(request.body) as Map;
            expect(body['guest_token'], 'g1.guest-1.secret');
            expect(body['installation_id'], 'inst-1');
            return jsonResponse({'guest_id': 'guest-1', 'guest_token': 'g1.guest-1.secret', 'created': false});
          }
          if (request.url.path == '/api/v1/passenger/request/current/') {
            expect(request.headers['Authorization'], 'Guest g1.guest-1.secret');
            expect(request.url.queryParameters.containsKey('direction'), isFalse);
            return jsonResponse({
              'request': requestJson(
                id: 'r-restored',
                status: 'acknowledged',
                direction: 'b_to_a',
                passengerId: 'guest-1',
                acknowledgedBy: 'd1',
              ),
            });
          }
          return jsonResponse({}, 404);
        },
      );

      // Restored from secure storage before any network call.
      final auth = DjangoAuthRepository(backend);
      expect(backend.session.role, SessionRole.guest);
      expect(auth.currentUser!.id, 'guest-1');

      await auth.signInAnonymously();
      final restored = await DjangoPassengerRepository(backend)
          .activeFor(passengerId: 'guest-1', serviceId: 'svc-1');

      expect(restored!.id, 'r-restored');
      expect(restored.status, RequestStatus.acknowledged);
      expect(restored.direction, Direction.bToA);
      expect(requests, ['POST /api/v1/passenger/session/', 'GET /api/v1/passenger/request/current/']);
    });

    test('guest signOut keeps credentials so the identity survives role switches', () async {
      final backend = await testBackend(
        handler: (request) async =>
            jsonResponse({'guest_id': 'guest-1', 'guest_token': 'g1.guest-1.secret', 'created': true}, 201),
      );
      final auth = DjangoAuthRepository(backend);
      await auth.signInAnonymously();
      await auth.signOut();
      expect(auth.currentUser, isNull);
      expect(await backend.session.store.read('guest.token'), 'g1.guest-1.secret');
    });

    test('invalid stored guest token is replaced transparently on 401', () async {
      var sessionCalls = 0;
      final backend = await testBackend(
        storedCredentials: {'session.role': 'guest', 'guest.token': 'g1.old.bad', 'guest.id': 'old'},
        handler: (request) async {
          if (request.url.path == '/api/v1/passenger/session/') {
            sessionCalls++;
            return jsonResponse({'guest_id': 'new', 'guest_token': 'g1.new.ok', 'created': true}, 201);
          }
          if (request.headers['Authorization'] == 'Guest g1.old.bad') {
            return jsonResponse({'error': {'code': 'authentication_failed', 'message': 'x'}}, 401);
          }
          return jsonResponse({'request': null});
        },
      );
      final body = await backend.client.get(
        '/api/v1/passenger/request/current/',
        query: {'service_id': 'svc-1'},
        auth: ApiAuth.guest,
      );
      expect(body, {'request': null});
      expect(sessionCalls, 1);
      expect(backend.session.guestId, 'new');
    });
  });
}
