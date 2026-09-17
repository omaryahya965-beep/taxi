import 'package:http/http.dart' as http;

/// Web: the browser owns connection management and timeouts.
http.Client createPlatformHttpClient() => http.Client();
