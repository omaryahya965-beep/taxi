import '../../core/network/api_client.dart';
import '../../core/network/auth_session_manager.dart';

Map<String, dynamic> _map(Object? raw) => Map<String, dynamic>.from(raw as Map);

List<Map<String, dynamic>> _results(Object? raw) => ((raw as Map)['results'] as List)
    .map((e) => Map<String, dynamic>.from(e as Map))
    .toList(growable: false);

class AuthApi {
  AuthApi(this._client, this._session);

  final ApiClient _client;
  final AuthSessionManager _session;

  Future<Map<String, dynamic>> login(String email, String password) async {
    final body = _map(await _client.post(
      '/api/auth/driver/login/',
      body: {'email': email.trim().toLowerCase(), 'password': password},
    ));
    await _session.saveDriverLogin(body);
    return body;
  }

  Future<Map<String, dynamic>> register({
    required String email,
    required String password,
    required String fullName,
    String? phone,
  }) async {
    final body = _map(await _client.post('/api/auth/driver/register/', body: {
      'email': email.trim().toLowerCase(),
      'password': password,
      'full_name': fullName.trim(),
      'phone': phone?.trim() ?? '',
    }));
    await _session.saveDriverLogin(body);
    return body;
  }

  Future<void> logout() async {
    final refresh = _session.refreshToken;
    if (refresh == null) return;
    await _client.post('/api/auth/logout/', body: {'refresh': refresh}, auth: ApiAuth.driver);
  }
}

class ServiceApi {
  ServiceApi(this._client);

  final ApiClient _client;

  Future<List<Map<String, dynamic>>> list() async => _results(await _client.get('/api/v1/services/'));

  Future<Map<String, dynamic>> detail(String serviceId) async =>
      _map(await _client.get('/api/v1/services/$serviceId/'));

  Future<List<Map<String, dynamic>>> activeDrivers(
    String serviceId, {
    String? direction,
    required ApiAuth auth,
  }) async =>
      _results(await _client.get(
        '/api/v1/services/$serviceId/drivers/',
        query: {'direction': ?direction},
        auth: auth,
      ));
}

class PassengerApi {
  PassengerApi(this._client);

  final ApiClient _client;

  Future<Map<String, dynamic>?> currentRequest(String serviceId, {String? direction}) async {
    final body = _map(await _client.get(
      '/api/v1/passenger/request/current/',
      query: {'service_id': serviceId, 'direction': ?direction},
      auth: ApiAuth.guest,
    ));
    final request = body['request'];
    return request == null ? null : _map(request);
  }

  Future<Map<String, dynamic>> waitHere({
    required String serviceId,
    required String direction,
    required double latitude,
    required double longitude,
  }) async =>
      _map(await _client.post(
        '/api/v1/passenger/wait-here/',
        body: {
          'service_id': serviceId,
          'direction': direction,
          'latitude': latitude,
          'longitude': longitude,
        },
        auth: ApiAuth.guest,
      ));

  Future<Map<String, dynamic>> cancel(String requestId) async =>
      _map(await _client.post('/api/v1/passenger/request/$requestId/cancel/', auth: ApiAuth.guest));
}

class DriverApi {
  DriverApi(this._client);

  final ApiClient _client;

  Future<Map<String, dynamic>> me() async => _map(await _client.get('/api/v1/driver/me/', auth: ApiAuth.driver));

  Future<Map<String, dynamic>> updateMe({String? vehicleNumber, int? availableSeats, int? seatCapacity}) async =>
      _map(await _client.patch(
        '/api/v1/driver/me/',
        body: {
          'vehicle_number': ?vehicleNumber,
          'available_seats': ?availableSeats,
          'seat_capacity': ?seatCapacity,
        },
        auth: ApiAuth.driver,
      ));

  Future<Map<String, dynamic>> startService({
    required String serviceId,
    required String direction,
    required double latitude,
    required double longitude,
    int? availableSeats,
  }) async =>
      _map(await _client.post(
        '/api/v1/driver/start-service/',
        body: {
          'service_id': serviceId,
          'direction': direction,
          'latitude': latitude,
          'longitude': longitude,
          'available_seats': ?availableSeats,
        },
        auth: ApiAuth.driver,
      ));

  Future<Map<String, dynamic>> endService() async =>
      _map(await _client.post('/api/v1/driver/end-service/', auth: ApiAuth.driver));

  Future<Map<String, dynamic>> updateLocation({
    required double latitude,
    required double longitude,
    int? availableSeats,
    double? heading,
  }) async =>
      _map(await _client.post(
        '/api/v1/driver/location/',
        body: {
          'latitude': latitude,
          'longitude': longitude,
          'heading': ?heading,
          'available_seats': ?availableSeats,
        },
        auth: ApiAuth.driver,
      ));

  /// Authoritative snapshot for the driver's own (server-derived) partition.
  Future<List<Map<String, dynamic>>> passengers() async =>
      _results(await _client.get('/api/v1/driver/passengers/', auth: ApiAuth.driver));

  Future<Map<String, dynamic>> acknowledge(String requestId) async =>
      _map(await _client.post('/api/v1/driver/passengers/$requestId/acknowledge/', auth: ApiAuth.driver));

  Future<Map<String, dynamic>> pickup(String requestId) async =>
      _map(await _client.post('/api/v1/driver/passengers/$requestId/pickup/', auth: ApiAuth.driver));

  /// The dispatch offer this driver currently holds, if any. Authoritative
  /// snapshot behind the realtime offer events (used after a reconnect).
  Future<Map<String, dynamic>> currentOffer() async =>
      _map(await _client.get('/api/v1/driver/offer/', auth: ApiAuth.driver));

  /// "تخطي": give the passenger up so the next-best driver is tried.
  Future<void> declineOffer(String requestId) async {
    await _client.post('/api/v1/driver/passengers/$requestId/decline/', auth: ApiAuth.driver);
  }

  Future<void> report({required String reportType, double? latitude, double? longitude}) async {
    await _client.post(
      '/api/v1/driver/reports/',
      body: {'report_type': reportType, 'latitude': latitude, 'longitude': longitude},
      auth: ApiAuth.driver,
    );
  }
}

/// Dynamic pickup routes. Positions are derived by the server from the
/// authenticated principal; the client only names the request.
class NavigationApi {
  NavigationApi(this._client);

  final ApiClient _client;

  Future<Map<String, dynamic>> pickupRoute(String requestId, {required ApiAuth auth}) async => _map(
        await _client.get(
          '/api/v1/navigation/pickup-route/',
          query: {'request_id': requestId},
          auth: auth,
        ),
      );
}
