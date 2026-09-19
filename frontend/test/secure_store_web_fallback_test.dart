// ignore_for_file: depend_on_referenced_packages
// Flutter Web secure storage throws UnsupportedError on a plain-HTTP origin
// (WebCrypto needs a secure context). That must not abort passenger session
// creation before the request is sent: the store falls back to memory only.
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/network/secure_store.dart';

class _InsecureContextPlatform extends FlutterSecureStoragePlatform {
  int calls = 0;
  Never _fail() {
    calls++;
    throw UnsupportedError('FlutterSecureStorageWeb only works in secure contexts');
  }

  @override
  Future<bool> containsKey({required String key, required Map<String, String> options}) async => _fail();
  @override
  Future<void> delete({required String key, required Map<String, String> options}) async => _fail();
  @override
  Future<void> deleteAll({required Map<String, String> options}) async => _fail();
  @override
  Future<String?> read({required String key, required Map<String, String> options}) async => _fail();
  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) async => _fail();
  @override
  Future<void> write({required String key, required String value, required Map<String, String> options}) async =>
      _fail();
}

void main() {
  test('unsupported (insecure-context) storage falls back to memory instead of throwing', () async {
    final platform = _InsecureContextPlatform();
    FlutterSecureStoragePlatform.instance = platform;
    final store = FlutterSecureStore(const FlutterSecureStorage());

    expect(await store.read('guest.token'), isNull);
    await store.write('guest.installation_id', 'inst-1');
    await store.write('guest.token', 'g1.a.b');
    expect(await store.read('guest.installation_id'), 'inst-1');
    expect(await store.read('guest.token'), 'g1.a.b');
    await store.delete('guest.token');
    expect(await store.read('guest.token'), isNull);
    expect(platform.calls, 1, reason: 'after the first UnsupportedError it stops probing the browser');
  });
}
