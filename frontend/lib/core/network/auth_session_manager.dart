import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import 'api_exception.dart';
import 'secure_store.dart';

enum SessionRole { none, driver, guest }

@immutable
class DriverAccount {
  const DriverAccount({
    required this.id,
    required this.email,
    this.fullName = '',
  });

  factory DriverAccount.fromJson(Map<String, dynamic> json) => DriverAccount(
        id: json['id'] as String,
        email: json['email'] as String? ?? '',
        fullName: json['full_name'] as String? ?? '',
      );

  final String id;
  final String email;
  final String fullName;

  Map<String, dynamic> toJson() =>
      {'id': id, 'email': email, 'full_name': fullName};
}

/// Owns every credential the app holds for the Django backend:
///
/// * driver JWT access/refresh tokens (refreshed once, single-flight),
/// * the passenger's guest token and installation id,
/// * which of the two is the active session.
///
/// It talks to the auth endpoints with a raw [http.Client] so token refresh
/// never recurses through [ApiClient].
class AuthSessionManager {
  AuthSessionManager({
    required this.baseUrl,
    required http.Client httpClient,
    required this.store,
    this.platform = '',
    String Function()? uuidFactory,
    DateTime Function()? clock,
  })  : _http = httpClient,
        _uuid = uuidFactory ?? (() => const Uuid().v4()),
        _now = clock ?? DateTime.now;

  static const _kRole = 'session.role';
  static const _kAccess = 'driver.access_token';
  static const _kRefresh = 'driver.refresh_token';
  static const _kAccount = 'driver.account';
  static const _kInstallation = 'guest.installation_id';
  static const _kGuestToken = 'guest.token';
  static const _kGuestId = 'guest.id';

  final String baseUrl;
  final http.Client _http;
  final SecureStore store;
  final String platform;
  final String Function() _uuid;

  final _expired = StreamController<void>.broadcast();
  final _changes = StreamController<SessionRole>.broadcast();
  Future<String?>? _refreshInFlight;
  Future<String>? _guestInFlight;
  final DateTime Function() _now;

  /// After a failed guest-session request nobody may POST again until this
  /// moment: the same error is rethrown locally. Stops any caller (screen,
  /// realtime reconnect, 401 retry) from turning one failure into a request
  /// storm; a 429 waits out the server's `retry_after_seconds`.
  DateTime? _guestBlockedUntil;
  ApiException? _guestBlockedError;

  /// A session that was just established is reused instead of re-POSTed.
  DateTime? _guestOkAt;
  static const _guestReuseWindow = Duration(seconds: 3);
  static const _guestFailureCooldown = Duration(seconds: 3);
  static const _guestMaxCooldown = Duration(minutes: 2);

  SessionRole role = SessionRole.none;
  String? accessToken;
  String? refreshToken;
  DriverAccount? driverAccount;
  String? installationId;
  String? guestToken;
  String? guestId;

  /// Fires when the driver session can no longer be refreshed (→ login screen).
  Stream<void> get sessionExpired => _expired.stream;

  Stream<SessionRole> get roleChanges => _changes.stream;

  bool get hasDriverSession => refreshToken != null && driverAccount != null;

  Future<void> restore() async {
    accessToken = await store.read(_kAccess);
    refreshToken = await store.read(_kRefresh);
    final account = await store.read(_kAccount);
    driverAccount = account == null
        ? null
        : DriverAccount.fromJson(jsonDecode(account) as Map<String, dynamic>);
    installationId = await store.read(_kInstallation);
    guestToken = await store.read(_kGuestToken);
    guestId = await store.read(_kGuestId);

    final stored = await store.read(_kRole);
    if (stored == 'driver' && hasDriverSession) {
      role = SessionRole.driver;
    } else if (stored == 'guest' && guestToken != null && guestId != null) {
      role = SessionRole.guest;
    } else {
      role = SessionRole.none;
    }
  }

  Future<void> _setRole(SessionRole next) async {
    role = next;
    await store.write(_kRole, next.name);
    _changes.add(next);
  }

  // --- driver ---------------------------------------------------------------

  Future<void> saveDriverLogin(Map<String, dynamic> body) async {
    accessToken = body['access'] as String;
    refreshToken = body['refresh'] as String;
    driverAccount =
        DriverAccount.fromJson(Map<String, dynamic>.from(body['user'] as Map));
    await store.write(_kAccess, accessToken!);
    await store.write(_kRefresh, refreshToken!);
    await store.write(_kAccount, jsonEncode(driverAccount!.toJson()));
    await _setRole(SessionRole.driver);
  }

  Future<void> clearDriver() async {
    accessToken = null;
    refreshToken = null;
    driverAccount = null;
    await store.delete(_kAccess);
    await store.delete(_kRefresh);
    await store.delete(_kAccount);
    if (role == SessionRole.driver) await _setRole(SessionRole.none);
  }

  /// Exchanges the refresh token once, even if many requests hit 401 together.
  ///
  /// Returns the new access token, or null when the refresh token is rejected
  /// (the session is then cleared and [sessionExpired] fires). Network failures
  /// throw [ApiException.network] and keep the session.
  Future<String?> refreshDriverToken() {
    return _refreshInFlight ??= _refresh().whenComplete(() {
      _refreshInFlight = null;
    });
  }

  Future<String?> _refresh() async {
    final token = refreshToken;
    if (token == null) {
      await _expire();
      return null;
    }
    http.Response response;
    try {
      response = await _http
          .post(
            Uri.parse('$baseUrl/api/auth/token/refresh/'),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({'refresh': token}),
          )
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      throw ApiException.network;
    }
    if (response.statusCode == 200) {
      final body = jsonDecode(utf8.decode(response.bodyBytes)) as Map;
      accessToken = body['access'] as String;
      await store.write(_kAccess, accessToken!);
      final rotated = body['refresh'] as String?;
      if (rotated != null) {
        refreshToken = rotated;
        await store.write(_kRefresh, rotated);
      }
      return accessToken;
    }
    if (response.statusCode == 401 || response.statusCode == 400) {
      await _expire();
      return null;
    }
    throw ApiException.fromResponse(response.statusCode, null);
  }

  Future<void> _expire() async {
    await clearDriver();
    _expired.add(null);
  }

  // --- guest ----------------------------------------------------------------

  /// Creates or restores the invisible passenger session and makes it active.
  ///
  /// Single-flight: concurrent callers share one request. A session that was
  /// established a moment ago is reused, and after a failure (notably HTTP 429)
  /// callers get the same error immediately, with no network call, until the
  /// cooldown ends -- so this can never loop against the server.
  Future<String> ensureGuestSession() {
    final inFlight = _guestInFlight;
    if (inFlight != null) return inFlight;
    final now = _now();
    final blockedUntil = _guestBlockedUntil;
    if (blockedUntil != null && now.isBefore(blockedUntil)) {
      return Future<String>.error(_guestBlockedError!);
    }
    final okAt = _guestOkAt;
    if (okAt != null &&
        guestToken != null &&
        guestId != null &&
        role == SessionRole.guest &&
        now.difference(okAt) < _guestReuseWindow) {
      return Future<String>.value(guestId!);
    }
    return _guestInFlight = _ensureGuest().then<String>((id) {
      _guestOkAt = _now();
      _guestBlockedUntil = null;
      _guestBlockedError = null;
      return id;
    }, onError: (Object e, StackTrace st) {
      var wait = _guestFailureCooldown;
      if (e is ApiException && e.statusCode == 429) {
        final seconds = e.details['retry_after_seconds'];
        wait = seconds is num && seconds > 0
            ? Duration(seconds: seconds.ceil())
            : const Duration(seconds: 30);
        if (wait > _guestMaxCooldown) wait = _guestMaxCooldown;
      }
      _guestBlockedUntil = _now().add(wait);
      _guestBlockedError = e is ApiException ? e : ApiException.network;
      Error.throwWithStackTrace(e, st);
    }).whenComplete(() {
      _guestInFlight = null;
    });
  }

  Future<String> _ensureGuest() async {
    if (installationId == null) {
      installationId = _uuid();
      await store.write(_kInstallation, installationId!);
    }
    http.Response response;
    try {
      response = await _http
          .post(
            Uri.parse('$baseUrl/api/v1/passenger/session/'),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({
              'installation_id': installationId,
              'guest_token': guestToken,
              'platform': platform,
            }),
          )
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      throw ApiException.network;
    }
    final body = response.bodyBytes.isEmpty
        ? null
        : jsonDecode(utf8.decode(response.bodyBytes));
    if (response.statusCode != 200 && response.statusCode != 201) {
      throw ApiException.fromResponse(response.statusCode, body);
    }
    final map = body as Map;
    guestToken = map['guest_token'] as String;
    guestId = map['guest_id'] as String;
    await store.write(_kGuestToken, guestToken!);
    await store.write(_kGuestId, guestId!);
    await _setRole(SessionRole.guest);
    return guestId!;
  }

  /// Leaves the active session. Guest credentials are kept on purpose so the
  /// same passenger identity (and any active request) comes back next time.
  Future<void> deactivate() async {
    if (role == SessionRole.driver) {
      await clearDriver();
    } else {
      await _setRole(SessionRole.none);
    }
  }

  Future<void> dispose() async {
    await _expired.close();
    await _changes.close();
  }
}
