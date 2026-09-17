import '../constants/app_strings.dart';
import '../errors/app_exception.dart';

/// Error returned by the Django API envelope
/// `{"error": {"code", "message", "details"}}`.
///
/// [message] is Arabic and safe to show; branch on [code].
class ApiException extends AppException {
  const ApiException(
    super.message, {
    required String super.code,
    this.statusCode,
    this.details = const {},
  });

  factory ApiException.fromResponse(int statusCode, Object? body) {
    if (body is Map && body['error'] is Map) {
      final error = body['error'] as Map;
      return ApiException(
        (error['message'] as String?) ?? ErrorMessages.generic,
        code: (error['code'] as String?) ?? 'error',
        statusCode: statusCode,
        details: error['details'] is Map
            ? Map<String, dynamic>.from(error['details'] as Map)
            : const {},
      );
    }
    return ApiException(
      statusCode >= 500 ? ErrorMessages.generic : ErrorMessages.network,
      code: statusCode >= 500 ? 'server_error' : 'http_$statusCode',
      statusCode: statusCode,
    );
  }

  static const network = ApiException(
    ErrorMessages.network,
    code: 'network_error',
  );

  static const sessionExpired = ApiException(
    ErrorMessages.session,
    code: 'session_expired',
    statusCode: 401,
  );

  final int? statusCode;
  final Map<String, dynamic> details;

  bool get isUnauthorized => statusCode == 401;
}
