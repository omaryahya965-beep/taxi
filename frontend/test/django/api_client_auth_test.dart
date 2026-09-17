import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:service_map/core/network/api_client.dart';
import 'package:service_map/core/network/api_exception.dart';
import 'package:service_map/core/network/auth_session_manager.dart';

import 'fakes.dart';

void main() {
  group('JWT refresh', () {
    test('401 → refresh once → retry original request with new token', () async {
      final seen = <String>[];
      var refreshCalls = 0;
      final backend = await testBackend(
        storedCredentials: driverCredentials(access: 'expired'),
        handler: (request) async {
          if (request.url.path == '/api/auth/token/refresh/') {
            refreshCalls++;
            expect(jsonDecode(request.body), {'refresh': 'refresh-1'});
            return jsonResponse({'access': 'fresh', 'refresh': 'refresh-2'});
          }
          seen.add(request.headers['Authorization']!);
          if (request.headers['Authorization'] == 'Bearer expired') {
            return jsonResponse({
              'error': {'code': 'token_not_valid', 'message': 'انتهت الجلسة', 'details': {}},
            }, 401);
          }
          return jsonResponse({'id': 'd1', 'status': 'offline'});
        },
      );

      final body = await backend.client.get('/api/v1/driver/me/', auth: ApiAuth.driver) as Map;
      expect(body['id'], 'd1');
      expect(refreshCalls, 1);
      expect(seen, ['Bearer expired', 'Bearer fresh']);
      expect(backend.session.accessToken, 'fresh');
      expect(backend.session.refreshToken, 'refresh-2'); // rotated token persisted
      expect(await backend.session.store.read('driver.refresh_token'), 'refresh-2');
    });

    test('concurrent 401s share a single refresh', () async {
      var refreshCalls = 0;
      final backend = await testBackend(
        storedCredentials: driverCredentials(access: 'expired'),
        handler: (request) async {
          if (request.url.path == '/api/auth/token/refresh/') {
            refreshCalls++;
            await Future<void>.delayed(const Duration(milliseconds: 30));
            return jsonResponse({'access': 'fresh', 'refresh': 'refresh-2'});
          }
          if (request.headers['Authorization'] == 'Bearer expired') {
            return jsonResponse({'error': {'code': 'token_not_valid', 'message': 'x'}}, 401);
          }
          return jsonResponse({'ok': true});
        },
      );
      await Future.wait([
        for (var i = 0; i < 5; i++) backend.client.get('/api/v1/driver/passengers/', auth: ApiAuth.driver),
      ]);
      expect(refreshCalls, 1);
    });

    test('rejected refresh clears the session, fires sessionExpired and throws', () async {
      final backend = await testBackend(
        storedCredentials: driverCredentials(access: 'expired'),
        handler: (request) async {
          if (request.url.path == '/api/auth/token/refresh/') {
            return jsonResponse({'error': {'code': 'token_not_valid', 'message': 'x'}}, 401);
          }
          return jsonResponse({'error': {'code': 'token_not_valid', 'message': 'x'}}, 401);
        },
      );
      var expiredEvents = 0;
      backend.session.sessionExpired.listen((_) => expiredEvents++);

      await expectLater(
        backend.client.get('/api/v1/driver/me/', auth: ApiAuth.driver),
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'session_expired')),
      );
      await Future<void>.delayed(Duration.zero);
      expect(expiredEvents, 1);
      expect(backend.session.role, SessionRole.none);
      expect(backend.session.refreshToken, isNull);
      expect(await backend.session.store.read('driver.refresh_token'), isNull);
    });

    test('refresh network failure keeps the session', () async {
      final backend = await testBackend(
        storedCredentials: driverCredentials(access: 'expired'),
        handler: (request) async {
          if (request.url.path == '/api/auth/token/refresh/') {
            throw http.ClientException('offline');
          }
          return jsonResponse({'error': {'code': 'token_not_valid', 'message': 'x'}}, 401);
        },
      );
      await expectLater(
        backend.client.get('/api/v1/driver/me/', auth: ApiAuth.driver),
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'network_error')),
      );
      expect(backend.session.role, SessionRole.driver);
      expect(backend.session.refreshToken, 'refresh-1');
    });

    test('error envelope maps to ApiException with Arabic message and code', () async {
      final backend = await testBackend(
        storedCredentials: driverCredentials(),
        handler: (request) async => jsonResponse({
          'error': {'code': 'already_acknowledged', 'message': 'تم قبول هذا الطلب من سائق آخر', 'details': {}},
        }, 409),
      );
      await expectLater(
        backend.client.post('/api/v1/driver/passengers/r1/acknowledge/', auth: ApiAuth.driver),
        throwsA(isA<ApiException>()
            .having((e) => e.code, 'code', 'already_acknowledged')
            .having((e) => e.statusCode, 'status', 409)
            .having((e) => e.message, 'message', 'تم قبول هذا الطلب من سائق آخر')),
      );
    });
  });

  group('driver login', () {
    test('login stores tokens securely and activates the driver role', () async {
      final backend = await testBackend(
        handler: (request) async {
          expect(request.url.path, '/api/auth/driver/login/');
          return jsonResponse({
            'access': 'a',
            'refresh': 'r',
            'user': {'id': 'user-1', 'email': 'driver@example.com', 'full_name': 'سائق', 'role': 'driver'},
            'driver': {'id': 'd1'},
          });
        },
      );
      await backend.auth.login(' Driver@Example.com ', 'pw');
      expect(backend.session.role, SessionRole.driver);
      expect(await backend.session.store.read('driver.access_token'), 'a');
      expect(await backend.session.store.read('session.role'), 'driver');
    });
  });
}
