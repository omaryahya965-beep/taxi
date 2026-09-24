// Rebuild budget for the live map inside the REAL passenger and driver
// dashboards: which map widgets rebuild on idle, on a GPS tick, on one
// realtime delta, and on a bottom-card-only state change. Counts come from
// the framework's own rebuild hook (debugOnRebuildDirtyWidget), so they are
// exact, not timings. See docs/MAPS_AND_GEO.md "Web rendering".
//
// On Flutter Web every frame re-rasterises the whole scene, so the budget is
// about not triggering frames and widget work that nothing asked for: the
// static geometry layers and the tile layer must never rebuild for these
// events, and a UI-only change must not touch the map at all.
import 'package:flutter/material.dart';
import 'package:flutter/widgets.dart' as widgets show debugOnRebuildDirtyWidget;
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/features/driver/driver_dashboard_screen.dart';
import 'package:service_map/features/passenger/passenger_dashboard_screen.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/driver_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/providers/service_provider.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/services/location_service.dart';
import 'package:service_map/services/map/osm_map_view.dart';
import 'package:service_map/services/map/service_area_layer.dart';

RouteConfig _config() => RouteConfig.fromJson({
      'id': 'svc-1',
      'name_ar': 'م',
      'start_name': 'أ',
      'end_name': 'ب',
      'version': 1,
      'route_geojson': {
        'type': 'LineString',
        'coordinates': [
          [35.190, 31.905],
          [35.204, 31.905],
        ],
      },
      'service_area_geojson': {
        'type': 'Polygon',
        'coordinates': [
          [
            [35.188, 31.902],
            [35.206, 31.902],
            [35.206, 31.908],
            [35.188, 31.908],
            [35.188, 31.902],
          ],
        ],
      },
      'bounds': {'sw_lat': 31.90, 'sw_lng': 35.18, 'ne_lat': 31.91, 'ne_lng': 35.21},
    });

Driver _driver(int i, {double? lat}) => DjangoMappers.driver({
      'id': 'd$i',
      'user_id': 'u$i',
      'service_id': 'svc-1',
      'direction': 'a_to_b',
      'vehicle_number': 'V$i',
      'status': 'online',
      'available_seats': 3,
      'latitude': lat ?? 31.903 + i * 0.0004,
      'longitude': 35.19 + i * 0.0005,
      'last_seen': DateTime.now().toUtc().toIso8601String(),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    });

PassengerRequest _request(int i, {double? lat, String? approaching}) =>
    DjangoMappers.passengerRequest({
      'id': 'r$i',
      'passenger_id': 'p$i',
      'service_id': 'svc-1',
      'direction': 'a_to_b',
      'status': 'waiting',
      'latitude': lat ?? 31.904 + i * 0.0003,
      'longitude': 35.192 + i * 0.0004,
      'approaching_driver_id': approaching,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
      'expires_at': DateTime.now().toUtc().add(const Duration(minutes: 20)).toIso8601String(),
    });

class _FakePassenger extends PassengerController {
  _FakePassenger(this.initial);
  final PassengerSession initial;
  @override
  PassengerSession build() => initial;
  void set(PassengerSession s) => state = s;
  @override
  Future<void> leaveScreen() async {}
}

class _FakeDriver extends DriverController {
  _FakeDriver(this.initial);
  final DriverSession initial;
  @override
  DriverSession build() => initial;
  void set(DriverSession s) => state = s;
  @override
  Future<void> leaveScreen() async {}
}

/// Map-side widget types whose rebuilds are budgeted.
const _tracked = <Type>{
  OsmLiveMapView,
  fm.FlutterMap,
  fm.TileLayer,
  fm.PolygonLayer,
  fm.PolylineLayer,
  ServiceAreaLayer,
  fm.MarkerLayer,
};

class _Counter {
  final counts = <String, int>{};
  int total = 0;
  void start() {
    counts.clear();
    total = 0;
    widgets.debugOnRebuildDirtyWidget = (element, _) {
      total++;
      final t = element.widget.runtimeType;
      // Generic layers print as e.g. `PolygonLayer<Object>`.
      final name = t.toString().split('<').first;
      if (_tracked.any((k) => k.toString().split('<').first == name)) {
        counts[name] = (counts[name] ?? 0) + 1;
      }
    };
  }

  Map<String, int> stop() {
    widgets.debugOnRebuildDirtyWidget = null;
    return Map.of(counts);
  }

  int of(Type t) => counts[t.toString().split('<').first] ?? 0;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  tester.takeException(); // benign attribution-widget layout warning headless
}

void main() {
  final counter = _Counter();
  tearDown(() => widgets.debugOnRebuildDirtyWidget = null);

  Future<void> measure(
    WidgetTester tester,
    String label,
    Future<void> Function() action, {
    required Map<Type, int> maxRebuilds,
  }) async {
    counter.start();
    await action();
    final counts = counter.stop();
    // ignore: avoid_print
    print('REBUILDS $label: $counts (all widgets: ${counter.total})');
    for (final e in maxRebuilds.entries) {
      expect(counter.of(e.key), lessThanOrEqualTo(e.value), reason: '$label: ${e.key} rebuilt ${counter.of(e.key)}x');
    }
  }

  // Static geometry and tiles: never rebuilt by any of these events.
  const staticNone = {
    fm.TileLayer: 0,
    fm.PolygonLayer: 0,
    fm.PolylineLayer: 0,
    ServiceAreaLayer: 0,
  };
  // A UI-only change must not reach the map widget at all.
  const mapUntouched = {
    ...staticNone,
    OsmLiveMapView: 0,
    fm.FlutterMap: 0,
    fm.MarkerLayer: 0,
  };

  testWidgets('passenger dashboard: idle, GPS tick, driver delta, UI-only change', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 850));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final config = _config();
    final initial = PassengerSession(
      loading: false,
      route: config,
      permission: LocationPermissionUi.granted,
      userLocation: const LatLngPoint(31.905, 35.197),
      drivers: [for (var i = 0; i < 8; i++) _driver(i)],
    );
    final fake = _FakePassenger(initial);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        passengerControllerProvider.overrideWith(() => fake),
        routeConfigProvider.overrideWith((ref) async => config),
      ],
      child: const MaterialApp(home: PassengerDashboardScreen()),
    ));
    await _settle(tester);
    await _settle(tester);

    await measure(tester, 'passenger idle 10s', () async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      tester.takeException();
    }, maxRebuilds: mapUntouched);

    await measure(tester, 'passenger own GPS tick', () async {
      fake.set(fake.state.copyWith(userLocation: const LatLngPoint(31.9051, 35.1971)));
      await _settle(tester);
    }, maxRebuilds: {...staticNone, OsmLiveMapView: 1, fm.FlutterMap: 1, fm.MarkerLayer: 1});

    await measure(tester, 'passenger sees one driver_updated', () async {
      final drivers = [...fake.state.drivers];
      drivers[3] = _driver(3, lat: 31.9061);
      fake.set(fake.state.copyWith(drivers: drivers));
      await _settle(tester);
    }, maxRebuilds: {...staticNone, OsmLiveMapView: 1, fm.FlutterMap: 1, fm.MarkerLayer: 1});

    await measure(tester, 'passenger bottom-card-only change (busy)', () async {
      fake.set(fake.state.copyWith(busy: true));
      await _settle(tester);
      fake.set(fake.state.copyWith(busy: false));
      await _settle(tester);
    }, maxRebuilds: mapUntouched);
  });

  testWidgets('driver dashboard: idle, GPS tick, passenger delta, UI-only change', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 850));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final config = _config();
    final me = _driver(99);
    final initial = DriverSession(
      driver: me,
      tracking: true,
      gpsReady: true,
      permission: LocationPermissionUi.granted,
      liveGps: const LatLngPoint(31.905, 35.197),
      waiting: [for (var i = 0; i < 8; i++) _request(i)],
    );
    final fake = _FakeDriver(initial);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        driverControllerProvider.overrideWith(() => fake),
        routeConfigProvider.overrideWith((ref) async => config),
      ],
      child: const MaterialApp(home: DriverDashboardScreen()),
    ));
    await _settle(tester);
    await _settle(tester);

    await measure(tester, 'driver idle 10s', () async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      tester.takeException();
    }, maxRebuilds: mapUntouched);

    await measure(tester, 'driver own GPS tick', () async {
      fake.set(fake.state.copyWith(liveGps: const LatLngPoint(31.9052, 35.1972)));
      await _settle(tester);
    }, maxRebuilds: {...staticNone, OsmLiveMapView: 1, fm.FlutterMap: 1, fm.MarkerLayer: 1});

    await measure(tester, 'driver sees one passenger_updated (أنا جاي badge)', () async {
      final waiting = [...fake.state.waiting];
      waiting[2] = _request(2, approaching: me.id);
      fake.set(fake.state.copyWith(waiting: waiting));
      await _settle(tester);
    }, maxRebuilds: {...staticNone, OsmLiveMapView: 1, fm.FlutterMap: 1, fm.MarkerLayer: 1});

    await measure(tester, 'driver bottom-card-only change (loading)', () async {
      fake.set(fake.state.copyWith(loading: true));
      await _settle(tester);
      fake.set(fake.state.copyWith(loading: false));
      await _settle(tester);
    }, maxRebuilds: mapUntouched);
  });
}
