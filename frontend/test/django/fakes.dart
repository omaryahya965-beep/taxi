import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:service_map/core/network/api_client.dart';
import 'package:service_map/core/network/auth_session_manager.dart';
import 'package:service_map/core/network/secure_store.dart';
import 'package:service_map/repositories/django/django_backend.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';

const baseUrl = 'http://api.test';

http.Response jsonResponse(Object body, [int status = 200]) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

Map<String, dynamic> requestJson({
  required String id,
  String status = 'waiting',
  String direction = 'a_to_b',
  String serviceId = 'svc-1',
  double latitude = 31.9051234567891,
  double longitude = 35.1981234567891,
  DateTime? updatedAt,
  DateTime? expiresAt,
  String? passengerId,
  String? acknowledgedBy,
  bool hasPendingOffer = false,
  bool previouslyOfferedToMe = false,
}) {
  final now = DateTime.now().toUtc();
  return {
    'id': id,
    'service_id': serviceId,
    'direction': direction,
    'latitude': latitude,
    'longitude': longitude,
    'status': status,
    'expires_at': (expiresAt ?? now.add(const Duration(minutes: 20))).toIso8601String(),
    'acknowledged_by': acknowledgedBy,
    'acknowledged_at': acknowledgedBy == null ? null : now.toIso8601String(),
    'picked_up_at': null,
    'cancelled_at': null,
    'created_at': now.subtract(const Duration(minutes: 1)).toIso8601String(),
    'updated_at': (updatedAt ?? now).toIso8601String(),
    'has_pending_offer': hasPendingOffer,
    'previously_offered_to_me': previouslyOfferedToMe,
    'passenger_id': ?passengerId,
  };
}

/// In-memory WebSocket that behaves like the Django consumer's handshake.
class FakeSocket implements RealtimeSocket {
  FakeSocket(this.server);

  final FakeRealtimeServer server;
  final _incoming = StreamController<dynamic>();
  final sent = <Map<String, dynamic>>[];
  int? _closeCode;
  bool closed = false;

  @override
  Stream<dynamic> get stream => _incoming.stream;

  @override
  int? get closeCode => _closeCode;

  @override
  void send(String data) {
    final message = Map<String, dynamic>.from(jsonDecode(data) as Map);
    sent.add(message);
    server.handle(this, message);
  }

  void push(Map<String, dynamic> frame) {
    if (!closed) _incoming.add(jsonEncode(frame));
  }

  /// Simulate the server/network dropping the connection.
  Future<void> drop([int? code]) async {
    if (closed) return;
    closed = true;
    _closeCode = code;
    await _incoming.close();
  }

  @override
  Future<void> close([int? code]) => drop(code);
}

class FakeRealtimeServer {
  final sockets = <FakeSocket>[];
  final authTokens = <String>[];
  final subscriptions = <String>[];
  Set<String> rejectTokens = {};
  Map<String, String> denyTopics = {};

  FakeSocket get current => sockets.last;

  Future<RealtimeSocket> connect(Uri uri) async {
    final socket = FakeSocket(this);
    sockets.add(socket);
    return socket;
  }

  void handle(FakeSocket socket, Map<String, dynamic> message) {
    scheduleMicrotask(() {
      switch (message['action']) {
        case 'auth':
          final token = message['token'] as String;
          authTokens.add(token);
          if (rejectTokens.contains(token)) {
            unawaited(socket.drop(4401));
          } else {
            socket.push({'type': 'auth_ok', 'role': message['scheme'] == 'bearer' ? 'driver' : 'passenger'});
          }
        case 'subscribe':
          final topic = message['topic'] as String;
          subscriptions.add(topic);
          final deny = denyTopics[topic];
          if (deny != null) {
            socket.push({'type': 'subscription_denied', 'topic': topic, 'code': deny});
          } else {
            socket.push({'type': 'subscribed', 'topic': topic, 'service_id': 'svc-1', 'direction': 'a_to_b'});
          }
      }
    });
  }

  void event(String type, String topic, Map<String, dynamic> data, {String? reason}) {
    current.push({
      'type': type,
      'topic': topic,
      'service_id': data['service_id'] ?? 'svc-1',
      'direction': data['direction'] ?? 'a_to_b',
      'data': data,
      'reason': ?reason,
    });
  }
}

Future<void> eventually(bool Function() condition, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Backend wired to a MockClient and a fake realtime server.
Future<DjangoBackend> testBackend({
  required Future<http.Response> Function(http.Request request) handler,
  FakeRealtimeServer? realtime,
  Map<String, String>? storedCredentials,
}) async {
  final client = MockClient(handler);
  final session = AuthSessionManager(
    baseUrl: baseUrl,
    httpClient: client,
    store: InMemorySecureStore(storedCredentials),
    uuidFactory: () => '00000000-0000-4000-8000-000000000001',
  );
  await session.restore();
  return DjangoBackend(
    session: session,
    client: ApiClient(baseUrl: baseUrl, httpClient: client, session: session),
    realtimeUri: Uri.parse('ws://api.test/ws/v1/realtime/'),
    socketConnector: realtime?.connect,
  );
}

Map<String, String> driverCredentials({String access = 'access-1', String refresh = 'refresh-1'}) => {
      'session.role': 'driver',
      'driver.access_token': access,
      'driver.refresh_token': refresh,
      'driver.account': jsonEncode({'id': 'user-1', 'email': 'driver@example.com', 'full_name': 'سائق'}),
    };

/// Backend for widget tests: no sessions stored, one empty service catalogue.
Future<DjangoBackend> offlineBackend() => testBackend(
      handler: (request) async => jsonResponse({'results': <Object>[]}),
    );
