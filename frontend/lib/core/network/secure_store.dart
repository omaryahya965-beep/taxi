import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Minimal key/value store for credentials (tokens never go to SharedPreferences).
abstract class SecureStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class FlutterSecureStore implements SecureStore {
  FlutterSecureStore([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  /// Flutter Web's secure storage needs WebCrypto, which browsers only expose
  /// on HTTPS / localhost. On a plain-HTTP origin (e.g. http://192.168.x.x
  /// dev over Wi-Fi) it throws [UnsupportedError] on every call -- which used
  /// to abort passenger session creation before any request was sent. In that
  /// case values are kept in memory only: nothing is written in plain text,
  /// the session just does not survive a page reload. HTTPS is unaffected.
  final Map<String, String> _memory = {};
  bool _unsupported = false;

  void _markUnsupported(Object e) {
    _unsupported = true;
  }

  @override
  Future<String?> read(String key) async {
    if (!_unsupported) {
      try {
        return await _storage.read(key: key);
      } on UnsupportedError catch (e) {
        _markUnsupported(e);
      }
    }
    return _memory[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (!_unsupported) {
      try {
        await _storage.write(key: key, value: value);
        return;
      } on UnsupportedError catch (e) {
        _markUnsupported(e);
      }
    }
    _memory[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _memory.remove(key);
    if (!_unsupported) {
      try {
        await _storage.delete(key: key);
      } on UnsupportedError catch (e) {
        _markUnsupported(e);
      }
    }
  }
}

class InMemorySecureStore implements SecureStore {
  InMemorySecureStore([Map<String, String>? initial])
      : values = {...?initial};

  final Map<String, String> values;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}
