import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../utils/latency_trace.dart';
import 'api_exception.dart';
import 'auth_session_manager.dart';

enum ApiAuth { none, driver, guest }

/// JSON HTTP client for the Django API.
///
/// * attaches `Bearer` (driver) or `Guest` (passenger) credentials,
/// * on a driver 401: refreshes once, retries the request once, and if the
///   refresh is rejected throws [ApiException.sessionExpired] (the session
///   manager has already broadcast the expiry so the UI returns to login),
/// * on a guest 401: re-establishes the guest session once and retries,
/// * maps error envelopes to [ApiException].
class ApiClient {
  ApiClient({
    required this.baseUrl,
    required http.Client httpClient,
    required this.session,
    /// Response (receive) timeout per request; connect timeout lives in the client.
    this.timeout = const Duration(seconds: 15),
  }) : _http = httpClient;

  final String baseUrl;
  final http.Client _http;
  final AuthSessionManager session;
  final Duration timeout;

  Future<Object?> get(
    String path, {
    Map<String, String>? query,
    ApiAuth auth = ApiAuth.none,
  }) =>
      _send('GET', path, query: query, auth: auth);

  Future<Object?> post(String path, {Object? body, ApiAuth auth = ApiAuth.none}) =>
      _send('POST', path, body: body, auth: auth);

  Future<Object?> patch(String path, {Object? body, ApiAuth auth = ApiAuth.none}) =>
      _send('PATCH', path, body: body, auth: auth);

  Future<Object?> put(String path, {Object? body, ApiAuth auth = ApiAuth.none}) =>
      _send('PUT', path, body: body, auth: auth);

  Future<Object?> _send(
    String method,
    String path, {
    Object? body,
    Map<String, String>? query,
    required ApiAuth auth,
    bool retried = false,
  }) async {
    final headers = <String, String>{
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
    };
    switch (auth) {
      case ApiAuth.driver:
        var token = session.accessToken;
        token ??= await session.refreshDriverToken();
        if (token == null) throw ApiException.sessionExpired;
        headers['Authorization'] = 'Bearer $token';
      case ApiAuth.guest:
        if (session.guestToken == null) await session.ensureGuestSession();
        headers['Authorization'] = 'Guest ${session.guestToken}';
      case ApiAuth.none:
        break;
    }

    final uri = Uri.parse('$baseUrl$path').replace(
      queryParameters: (query == null || query.isEmpty) ? null : query,
    );
    final actionId = LatencyTrace.currentId;
    if (actionId != null) headers['X-Action-Id'] = actionId;
    final request = http.Request(method, uri)..headers.addAll(headers);
    if (body != null) request.body = jsonEncode(body);
    if (actionId != null) LatencyTrace.mark('request-send');

    http.Response response;
    try {
      response = await http.Response.fromStream(
        await _http.send(request).timeout(timeout),
      ).timeout(timeout);
    } on ApiException {
      rethrow;
    } catch (_) {
      throw ApiException.network;
    }

    if (actionId != null) LatencyTrace.mark('response-received');

    if (response.statusCode == 401 && !retried) {
      if (auth == ApiAuth.driver) {
        final refreshed = await session.refreshDriverToken();
        if (refreshed == null) throw ApiException.sessionExpired;
        return _send(method, path, body: body, query: query, auth: auth, retried: true);
      }
      if (auth == ApiAuth.guest) {
        await session.ensureGuestSession();
        return _send(method, path, body: body, query: query, auth: auth, retried: true);
      }
    }

    final decoded = response.bodyBytes.isEmpty
        ? null
        : _tryDecode(utf8.decode(response.bodyBytes));
    if (response.statusCode >= 400) {
      if (response.statusCode == 401 && auth == ApiAuth.driver) {
        throw ApiException.sessionExpired;
      }
      throw ApiException.fromResponse(response.statusCode, decoded);
    }
    return decoded;
  }

  static Object? _tryDecode(String raw) {
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }
}
