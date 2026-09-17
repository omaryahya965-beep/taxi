import 'package:flutter/foundation.dart';

/// Reads configuration from `--dart-define` first, then the bundled `.env`.
class Env {
  Env._();

  static String _fromEnv(String key) {
    const dartDefines = {
      'API_BASE_URL': String.fromEnvironment('API_BASE_URL'),
      'WS_BASE_URL': String.fromEnvironment('WS_BASE_URL'),
    };
    final fromDefine = dartDefines[key] ?? '';
    if (fromDefine.trim().isNotEmpty) {
      return fromDefine.trim();
    }
    try {
      return _dotenvReader(key).trim();
    } catch (_) {
      return '';
    }
  }

  static String Function(String key) _dotenvReader = (_) => '';

  static void attachDotenvReader(String Function(String key) reader) {
    _dotenvReader = reader;
  }

  static String get apiBaseUrl => _fromEnv('API_BASE_URL');
  static String get wsBaseUrl => _fromEnv('WS_BASE_URL');
}

class AppConfig {
  const AppConfig({
    this.apiBaseUrl = '',
    this.wsBaseUrl = '',
  });

  factory AppConfig.fromEnv() {
    return AppConfig(
      apiBaseUrl: Env.apiBaseUrl,
      wsBaseUrl: Env.wsBaseUrl,
    );
  }

  final String apiBaseUrl;
  final String wsBaseUrl;

  /// Django base URL. The Android emulator reaches the host machine via 10.0.2.2.
  String get resolvedApiBaseUrl {
    final raw = apiBaseUrl.isNotEmpty ? apiBaseUrl : _defaultApiBaseUrl();
    return raw.endsWith('/') ? raw.substring(0, raw.length - 1) : raw;
  }

  Uri get realtimeUri {
    if (wsBaseUrl.isNotEmpty) return Uri.parse(wsBaseUrl);
    final api = Uri.parse(resolvedApiBaseUrl);
    return api.replace(
      scheme: api.scheme == 'https' ? 'wss' : 'ws',
      path: '${api.path}/ws/v1/realtime/'.replaceAll('//', '/'),
    );
  }

  static String _defaultApiBaseUrl() {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      return 'http://10.0.2.2:8000';
    }
    return 'http://localhost:8000';
  }
}
