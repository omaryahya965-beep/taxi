# Frontend: Flutter app

Arabic-first (RTL) client for passengers and drivers. Talks only to the Django backend
(REST + WebSocket); see the root [README](../README.md) for running everything.

```bash
flutter pub get
flutter run -d chrome --dart-define=API_BASE_URL=http://localhost:8000          # driver, web
flutter run -d emulator-5554 --dart-define=API_BASE_URL=http://10.0.2.2:8000     # passenger, Android emulator
```

`API_BASE_URL` / `WS_BASE_URL` come from `--dart-define` or `.env` (see `.env.example`).

## Structure

```
lib/
  core/
    config/        AppConfig (API/WS URLs; Android emulator default 10.0.2.2)
    network/       ApiClient, AuthSessionManager (JWT + guest token), secure storage, HTTP client factory
    cache/         RouteCache (RouteConfig keyed by Service.version)
    utils/         GpsWriteGate (adaptive driver GPS writes), geo helpers, devLog
  services/
    api/           AuthApi, ServiceApi, PassengerApi, DriverApi
    realtime/      RealtimeWebSocketClient, SnapshotDeltaSync, keyed stores
    map/           OpenStreetMap view (flutter_map), camera, clustering
    location_service.dart
  repositories/    interfaces + django/ implementations
  providers/       session, passenger/driver controllers, markers, route config
  features/        screens (no HTTP or socket code)
test/
  django/          mapping, JWT refresh, guest restore, reducers, reconnect/resync, direction, markers
  live/            optional run against a live backend (LIVE_API_BASE_URL)
```

## Checks

```bash
flutter analyze
flutter test
flutter build web
flutter build apk --debug
```

Android debug builds allow cleartext HTTP to a local backend
(`android/app/src/debug/res/xml/network_security_config.xml`); release builds do not.
