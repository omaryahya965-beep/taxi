import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../core/config/env.dart';
import '../../core/network/api_client.dart';
import '../../core/network/auth_session_manager.dart';
import '../../core/network/http_client_factory.dart';
import '../../core/network/secure_store.dart';
import '../../services/api/backend_apis.dart';
import '../../services/realtime/realtime_ws_client.dart';
import '../../core/utils/dev_log.dart';

/// Wiring for the Django backend: one credential manager, one HTTP client,
/// the typed API services and one realtime socket per signed-in role.
class DjangoBackend {
  DjangoBackend({
    required this.session,
    required this.client,
    required this.realtimeUri,
    this.socketConnector,
  })  : auth = AuthApi(client, session),
        services = ServiceApi(client),
        passengers = PassengerApi(client),
        drivers = DriverApi(client),
        navigation = NavigationApi(client);

  static Future<DjangoBackend> create(
    AppConfig config, {
    SecureStore? store,
    http.Client? httpClient,
  }) async {
    final baseUrl = config.resolvedApiBaseUrl;
    final httpC = httpClient ?? createHttpClient();
    final session = AuthSessionManager(
      baseUrl: baseUrl,
      httpClient: httpC,
      store: store ?? FlutterSecureStore(),
      platform: kIsWeb ? 'web' : defaultTargetPlatform.name,
    );
    try {
      await session.restore();
    } catch (e) {
      devLog('[DJANGO] session restore failed: $e');
    }
    devLog('[DJANGO] api=$baseUrl ws=${config.realtimeUri} role=${session.role.name}');
    return DjangoBackend(
      session: session,
      client: ApiClient(baseUrl: baseUrl, httpClient: httpC, session: session),
      realtimeUri: config.realtimeUri,
    );
  }

  final AuthSessionManager session;
  final ApiClient client;
  final Uri realtimeUri;
  final AuthApi auth;
  final ServiceApi services;
  final PassengerApi passengers;
  final DriverApi drivers;
  final NavigationApi navigation;
  final RealtimeSocketConnector? socketConnector;

  RealtimeWebSocketClient? _driverSocket;
  RealtimeWebSocketClient? _guestSocket;

  ApiAuth get activeAuth => session.role == SessionRole.driver ? ApiAuth.driver : ApiAuth.guest;

  RealtimeWebSocketClient driverRealtime() => _driverSocket ??= RealtimeWebSocketClient(
        uri: realtimeUri,
        connector: socketConnector,
        credentials: ({bool forceRefresh = false}) async {
          var token = session.accessToken;
          if (forceRefresh || token == null) {
            token = await session.refreshDriverToken();
          }
          return token == null ? null : RealtimeCredentials(RealtimeScheme.bearer, token);
        },
      );

  RealtimeWebSocketClient guestRealtime() => _guestSocket ??= RealtimeWebSocketClient(
        uri: realtimeUri,
        connector: socketConnector,
        credentials: ({bool forceRefresh = false}) async {
          if (forceRefresh || session.guestToken == null) {
            await session.ensureGuestSession();
          }
          final token = session.guestToken;
          return token == null ? null : RealtimeCredentials(RealtimeScheme.guest, token);
        },
      );

  RealtimeWebSocketClient activeRealtime() =>
      session.role == SessionRole.driver ? driverRealtime() : guestRealtime();

  /// Close sockets when the signed-in role changes (logout, role switch).
  Future<void> closeRealtime() async {
    final driver = _driverSocket;
    final guest = _guestSocket;
    _driverSocket = null;
    _guestSocket = null;
    await driver?.dispose();
    await guest?.dispose();
  }
}
