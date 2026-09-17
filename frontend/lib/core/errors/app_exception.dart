class AppException implements Exception {
  const AppException(this.message, {this.code});

  /// Arabic, user-facing.
  final String message;

  /// Stable machine-readable code; logic branches on this, never on [message].
  final String? code;

  @override
  String toString() => message;
}

/// Client-side error codes (server codes come from the API error envelope).
class AppErrorCodes {
  AppErrorCodes._();

  static const sessionExpired = 'session_expired';
  static const reconnecting = 'reconnecting';
  static const network = 'network_error';
}
