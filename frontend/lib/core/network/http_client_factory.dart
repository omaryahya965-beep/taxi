import 'package:http/http.dart' as http;

import 'http_client_factory_stub.dart'
    if (dart.library.io) 'http_client_factory_io.dart' as platform;

/// The app's single HTTP client (connection reuse, one set of timeouts).
///
/// On mobile/desktop the TCP connect timeout is bounded separately from the
/// per-request response timeout enforced by [ApiClient].
http.Client createHttpClient() => platform.createPlatformHttpClient();
