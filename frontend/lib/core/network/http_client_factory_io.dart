import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

const connectTimeout = Duration(seconds: 8);

http.Client createPlatformHttpClient() {
  final client = HttpClient()
    ..connectionTimeout = connectTimeout
    ..idleTimeout = const Duration(seconds: 30);
  return IOClient(client);
}
