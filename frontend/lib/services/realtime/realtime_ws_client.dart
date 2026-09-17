import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../../core/utils/dev_log.dart';

enum RealtimeConnectionStatus { idle, connecting, connected, reconnecting, unauthorized, closed }

enum RealtimeScheme { bearer, guest }

@immutable
class RealtimeCredentials {
  const RealtimeCredentials(this.scheme, this.token);

  final RealtimeScheme scheme;
  final String token;
}

/// Returns credentials for the socket; `forceRefresh` is set after the server
/// rejected the previous token (close code 4401). Return null to stop.
typedef RealtimeCredentialsProvider = Future<RealtimeCredentials?> Function({bool forceRefresh});

/// Minimal socket surface so tests can inject a fake connection.
abstract class RealtimeSocket {
  Stream<dynamic> get stream;
  void send(String data);
  Future<void> close([int? code]);
  int? get closeCode;
}

typedef RealtimeSocketConnector = Future<RealtimeSocket> Function(Uri uri);

class _ChannelSocket implements RealtimeSocket {
  _ChannelSocket(this._channel);

  final WebSocketChannel _channel;

  @override
  Stream<dynamic> get stream => _channel.stream;

  @override
  void send(String data) => _channel.sink.add(data);

  @override
  Future<void> close([int? code]) async => _channel.sink.close(code);

  @override
  int? get closeCode => _channel.closeCode;
}

Future<RealtimeSocket> _defaultConnector(Uri uri) async {
  final channel = WebSocketChannel.connect(uri);
  await channel.ready;
  return _ChannelSocket(channel);
}

@immutable
class RealtimeSubscription {
  const RealtimeSubscription._(this.topic, [this.params = const {}]);

  /// Driver: waiting passengers of the driver's own partition (server-derived).
  const RealtimeSubscription.passengers() : this._('passengers');

  /// Passenger: own request updates.
  const RealtimeSubscription.myRequests() : this._('my_requests');

  /// Anyone: drivers on one route + direction.
  RealtimeSubscription.fleet({required String serviceId, required String direction})
      : this._('fleet', {'service_id': serviceId, 'direction': direction});

  final String topic;
  final Map<String, String> params;

  Map<String, dynamic> toMessage() => {'action': 'subscribe', 'topic': topic, ...params};
}

/// Server frame: an event (`passenger_added`, …) or a control message
/// (`subscribed`, `subscription_denied`, `subscription_revoked`, …).
@immutable
class RealtimeMessage {
  const RealtimeMessage(this.raw);

  final Map<String, dynamic> raw;

  String get type => raw['type'] as String? ?? '';
  String? get topic => raw['topic'] as String?;
  String? get reason => raw['reason'] as String?;
  String? get code => raw['code'] as String?;
  String? get serviceId => raw['service_id'] as String?;
  String? get direction => raw['direction'] as String?;
  Map<String, dynamic> get data =>
      raw['data'] is Map ? Map<String, dynamic>.from(raw['data'] as Map) : const {};
}

/// One authenticated WebSocket with automatic reconnection.
///
/// * Reconnects with exponential backoff and jitter.
/// * Re-authenticates and re-sends every desired subscription after reconnect.
///   The server answers each with `subscribed`, which is the consumer's cue to
///   fetch an authoritative REST snapshot: events missed while offline are
///   never assumed to have arrived.
/// * Re-subscribes automatically when the server revokes a subscription (e.g.
///   the driver switched direction), so the new partition is picked up.
class RealtimeWebSocketClient {
  RealtimeWebSocketClient({
    required this.uri,
    required this.credentials,
    RealtimeSocketConnector? connector,
    Random? random,
    this.initialBackoff = const Duration(seconds: 1),
    this.maxBackoff = const Duration(seconds: 30),
    this.authTimeout = const Duration(seconds: 8),
    this.pingInterval = const Duration(seconds: 25),
    this.idleCloseDelay = const Duration(seconds: 20),
  })  : _connector = connector ?? _defaultConnector,
        _random = random ?? Random();

  final Uri uri;
  final RealtimeCredentialsProvider credentials;
  final RealtimeSocketConnector _connector;
  final Random _random;
  final Duration initialBackoff;
  final Duration maxBackoff;
  final Duration authTimeout;
  final Duration pingInterval;

  /// With no subscriptions left for this long, the socket is closed (it is
  /// reopened by the next [subscribe]). Avoids idle sockets after leaving a screen.
  final Duration idleCloseDelay;

  final _messages = StreamController<RealtimeMessage>.broadcast();
  final _status = StreamController<RealtimeConnectionStatus>.broadcast();
  final Map<String, RealtimeSubscription> _desired = {};

  RealtimeSocket? _socket;
  StreamSubscription<dynamic>? _socketSub;
  Timer? _reconnectTimer;
  Timer? _pingTimer;
  Timer? _authTimer;
  Timer? _idleTimer;
  bool _authenticated = false;
  bool _running = false;
  bool _forceRefresh = false;
  int _attempt = 0;
  RealtimeConnectionStatus _current = RealtimeConnectionStatus.idle;

  /// Delays actually scheduled, exposed for tests and diagnostics.
  final List<Duration> scheduledDelays = [];

  Stream<RealtimeMessage> get messages => _messages.stream;
  Stream<RealtimeConnectionStatus> get statuses => _status.stream;
  RealtimeConnectionStatus get status => _current;
  bool get isAuthenticated => _authenticated;

  void subscribe(RealtimeSubscription subscription) {
    _idleTimer?.cancel();
    _desired[subscription.topic] = subscription;
    if (!_running) {
      unawaited(start());
    } else if (_authenticated) {
      _sendJson(subscription.toMessage());
    }
  }

  void unsubscribe(String topic) {
    if (_desired.remove(topic) != null && _authenticated) {
      _sendJson({'action': 'unsubscribe', 'topic': topic});
    }
    if (_desired.isEmpty && _running) {
      _idleTimer?.cancel();
      _idleTimer = Timer(idleCloseDelay, () {
        if (_desired.isEmpty) unawaited(stop());
      });
    }
  }

  Future<void> start() async {
    if (_running) return;
    _running = true;
    await _connect();
  }

  Future<void> stop() async {
    _running = false;
    _attempt = 0;
    _desired.clear();
    _cancelTimers();
    await _teardownSocket();
    _setStatus(RealtimeConnectionStatus.closed);
  }

  Future<void> dispose() async {
    await stop();
    await _messages.close();
    await _status.close();
  }

  Duration nextBackoff(int attempt) {
    final exp = initialBackoff.inMilliseconds * pow(2, min(attempt, 16));
    final capped = min(exp.toDouble(), maxBackoff.inMilliseconds.toDouble());
    // "Equal jitter": at least half the capped delay, up to the full delay.
    final jittered = capped / 2 + _random.nextDouble() * capped / 2;
    return Duration(milliseconds: jittered.round());
  }

  Future<void> _connect() async {
    if (!_running) return;
    _setStatus(_attempt == 0 ? RealtimeConnectionStatus.connecting : RealtimeConnectionStatus.reconnecting);

    RealtimeCredentials? creds;
    try {
      creds = await credentials(forceRefresh: _forceRefresh);
    } catch (e) {
      devLog('[WS] credentials unavailable: $e');
      _scheduleReconnect();
      return;
    }
    _forceRefresh = false;
    if (creds == null) {
      _running = false;
      _setStatus(RealtimeConnectionStatus.unauthorized);
      return;
    }

    try {
      final socket = await _connector(uri);
      if (!_running) {
        await socket.close();
        return;
      }
      _socket = socket;
      _socketSub = socket.stream.listen(
        _onFrame,
        onDone: () => _onSocketClosed(socket.closeCode),
        onError: (Object e) => _onSocketClosed(null),
        cancelOnError: true,
      );
      _sendJson({
        'action': 'auth',
        'scheme': creds.scheme.name,
        'token': creds.token,
      });
      _authTimer = Timer(authTimeout, () {
        if (!_authenticated) unawaited(_socket?.close());
      });
    } catch (e) {
      devLog('[WS] connect failed: $e');
      await _teardownSocket();
      _scheduleReconnect();
    }
  }

  void _onFrame(dynamic frame) {
    if (frame is! String) return;
    Map<String, dynamic> json;
    try {
      json = Map<String, dynamic>.from(jsonDecode(frame) as Map);
    } catch (_) {
      return;
    }
    final message = RealtimeMessage(json);
    switch (message.type) {
      case 'auth_ok':
        _authTimer?.cancel();
        _authenticated = true;
        _attempt = 0;
        _setStatus(RealtimeConnectionStatus.connected);
        for (final sub in _desired.values) {
          _sendJson(sub.toMessage());
        }
        _pingTimer?.cancel();
        _pingTimer = Timer.periodic(pingInterval, (_) => _sendJson({'action': 'ping'}));
      case 'subscription_revoked':
        final topic = message.topic;
        final desired = topic == null ? null : _desired[topic];
        if (desired != null) {
          _sendJson(desired.toMessage());
        }
      case 'pong':
        return;
    }
    if (!_messages.isClosed) _messages.add(message);
  }

  Future<void> _onSocketClosed(int? code) async {
    final wasAuthenticated = _authenticated;
    await _teardownSocket();
    if (!_running) return;
    if (code == 4401) {
      // Token rejected or expired: refresh before the next attempt.
      _forceRefresh = true;
      if (!wasAuthenticated) _attempt++;
    }
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (!_running) return;
    _setStatus(RealtimeConnectionStatus.reconnecting);
    final delay = nextBackoff(_attempt);
    _attempt++;
    scheduledDelays.add(delay);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () => unawaited(_connect()));
  }

  Future<void> _teardownSocket() async {
    _authenticated = false;
    _authTimer?.cancel();
    _pingTimer?.cancel();
    final sub = _socketSub;
    _socketSub = null;
    await sub?.cancel();
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      try {
        await socket.close();
      } catch (_) {}
    }
  }

  void _cancelTimers() {
    _idleTimer?.cancel();
    _reconnectTimer?.cancel();
    _pingTimer?.cancel();
    _authTimer?.cancel();
  }

  void _sendJson(Map<String, dynamic> message) {
    try {
      _socket?.send(jsonEncode(message));
    } catch (_) {}
  }

  void _setStatus(RealtimeConnectionStatus next) {
    if (_current == next) return;
    _current = next;
    if (!_status.isClosed) _status.add(next);
  }
}
