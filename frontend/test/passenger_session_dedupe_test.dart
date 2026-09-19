// The passenger session (POST /api/v1/passenger/session/) is requested only
// when genuinely needed: single-flight, reused once established, never
// re-POSTed by rebuilds / service selection / GPS, and never auto-retried in a
// loop after a failure (HTTP 429 waits out the server's retry_after_seconds).
// Only request COUNTS are asserted -- no millisecond timing.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:service_map/core/network/api_client.dart';
import 'package:service_map/core/network/api_exception.dart';
import 'package:service_map/core/network/auth_session_manager.dart';
import 'package:service_map/core/network/secure_store.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/auth_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/providers/service_provider.dart';
import 'package:service_map/repositories/django/django_backend.dart';
import 'package:service_map/services/location_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'django/fakes.dart';

const _sessionPath = '/api/v1/passenger/session/';

class _Gps extends LocationService {
  final ctl = StreamController<LatLngPoint>.broadcast();
  @override
  Future<LocationPermissionUi> checkPermission() async => LocationPermissionUi.granted;
  @override
  Future<LatLngPoint?> getLastKnownFresh() async => null;
  @override
  Future<LatLngPoint> getCurrent() async => const LatLngPoint(31.9, 35.2);
  @override
  Stream<LatLngPoint> watch({int intervalSeconds = 5, double distanceFilter = 0}) => ctl.stream;
  @override
  Future<void> stop() async {}
}

class _Harness {
  _Harness(this.mode);
  String mode; // ok | 429
  int sessionPosts = 0;
  DateTime now = DateTime(2026, 1, 1);
  late final AuthSessionManager session;
  late final DjangoBackend backend;
  final gps = _Gps();

  Future<http.Response> handle(http.Request r) async {
    if (r.url.path == _sessionPath) {
      sessionPosts++;
      if (mode == '429') {
        return jsonResponse({
          'error': {'code': 'rate_limited', 'message': 'انتظر', 'details': {'retry_after_seconds': 20}}
        }, 429);
      }
      return jsonResponse({'guest_id': 'g1', 'guest_token': 'g1.g1.s', 'created': true}, 201);
    }
    return jsonResponse({'results': <Object>[], 'request': null});
  }

  static Future<_Harness> create(String mode) async {
    final h = _Harness(mode);
    final client = MockClient(h.handle);
    h.session = AuthSessionManager(
      baseUrl: baseUrl,
      httpClient: client,
      store: InMemorySecureStore(),
      uuidFactory: () => '00000000-0000-4000-8000-000000000001',
      clock: () => h.now,
    );
    await h.session.restore();
    h.backend = DjangoBackend(
      session: h.session,
      client: ApiClient(baseUrl: baseUrl, httpClient: client, session: h.session),
      realtimeUri: Uri.parse('ws://api.test/ws/v1/realtime/'),
      socketConnector: FakeRealtimeServer().connect,
    );
    return h;
  }

  Future<ProviderContainer> container() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    return ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      djangoBackendProvider.overrideWithValue(backend),
      locationServiceProvider.overrideWithValue(gps),
    ]);
  }
}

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

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 300));

void main() {
  test('passenger initialization sends exactly one session POST and later calls reuse it', () async {
    final h = await _Harness.create('ok');
    final c = await h.container();
    addTearDown(c.dispose);
    final s = c.read(sessionProvider.notifier);

    await s.ensurePassengerSession();
    await s.ensurePassengerSession();
    await s.ensurePassengerSession();

    expect(h.sessionPosts, 1);
    expect(c.read(sessionProvider).isGuestPassenger, isTrue);
  });

  test('simultaneous ensure calls share one request (session manager and controller level)', () async {
    final h = await _Harness.create('ok');
    final c = await h.container();
    addTearDown(c.dispose);

    await Future.wait([
      for (var i = 0; i < 6; i++) h.session.ensureGuestSession(),
      for (var i = 0; i < 6; i++) c.read(sessionProvider.notifier).ensurePassengerSession(),
    ]);

    expect(h.sessionPosts, 1);
  });

  test('rebuilds, service selection and GPS updates never re-POST the session', () async {
    final h = await _Harness.create('ok');
    final c = await h.container();
    addTearDown(c.dispose);
    await c.read(sessionProvider.notifier).ensurePassengerSession();
    await c.read(selectedServiceProvider.notifier).select(_svc('batin'));
    c.read(passengerControllerProvider);
    await _settle();
    expect(h.sessionPosts, 1);

    for (var i = 0; i < 5; i++) {
      c.read(passengerControllerProvider);
      c.read(sessionProvider);
    }
    await c.read(selectedServiceProvider.notifier).select(_svc('tira'));
    await _settle();
    await c.read(selectedServiceProvider.notifier).select(_svc('batin'));
    await _settle();
    for (var i = 0; i < 5; i++) {
      h.gps.ctl.add(LatLngPoint(31.9 + i * 0.0001, 35.2));
    }
    await _settle();

    expect(h.sessionPosts, 1, reason: 'the base passenger identity is independent of the selected service');
  });

  test('429 is not retried in a loop: one POST, then local errors until retry_after passes', () async {
    final h = await _Harness.create('429');

    Future<Object?> attempt() async {
      try {
        await h.session.ensureGuestSession();
        return null;
      } catch (e) {
        return e;
      }
    }

    final first = await attempt();
    expect(first, isA<ApiException>());
    expect((first as ApiException).statusCode, 429);
    expect(h.sessionPosts, 1);

    // A storm of callers (screen, realtime reconnect, 401 retry ...) inside the window.
    for (var i = 0; i < 50; i++) {
      final e = await attempt();
      expect((e as ApiException).statusCode, 429);
    }
    expect(h.sessionPosts, 1, reason: 'no network call while the server told us to wait');

    // Later, deliberate retry once the wait has passed.
    h.now = h.now.add(const Duration(seconds: 21));
    h.mode = 'ok';
    await h.session.ensureGuestSession();
    expect(h.sessionPosts, 2);
  });

  test('a failed initialization stays stable through the passenger flow until explicit retry', () async {
    final h = await _Harness.create('429');
    final c = await h.container();
    addTearDown(c.dispose);

    await expectLater(c.read(sessionProvider.notifier).ensurePassengerSession(), throwsA(isA<ApiException>()));
    await c.read(selectedServiceProvider.notifier).select(_svc('batin'));
    c.read(passengerControllerProvider);
    await Future<void>.delayed(const Duration(seconds: 2));

    expect(h.sessionPosts, 1, reason: 'nothing re-triggers initialization after the failure');

    h.now = h.now.add(const Duration(seconds: 21));
    h.mode = 'ok';
    await c.read(sessionProvider.notifier).ensurePassengerSession();
    expect(h.sessionPosts, 2);
    expect(c.read(sessionProvider).isGuestPassenger, isTrue);
  });
}
