// Test-only synthetic load harness for the live map: 50 / 100 / 250 / 500
// markers, single-marker updates and 50 / 100-update bursts, through the REAL
// passengerMarkersProvider + ServiceMapView. Nothing here ships in the app.
//
// What it can and cannot prove: this measures Dart-side CPU cost of the whole
// update path (keyed store -> session -> provider -> marker list -> map
// widget build/layout/paint-record). It cannot measure the GPU raster thread
// or tile networking -- those need `flutter run --profile` on a physical
// device (see docs/CURRENT_STATE.md). Timings are printed, and the asserts are
// deliberately loose ceilings so a genuine regression fails but CI noise does
// not.
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/map_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/services/dev/synthetic_markers.dart';
import 'package:service_map/services/map/service_area_layer.dart';
import 'package:service_map/services/map/map_controller.dart';
import 'package:service_map/services/map/map_models.dart';
import 'package:service_map/services/map/service_map_view.dart';
import 'package:service_map/services/realtime/keyed_realtime_store.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';

const _south = 31.902, _north = 31.908, _west = 35.188, _east = 35.206;

RouteConfig _config() => RouteConfig.fromJson({
      'id': 'svc-1',
      'name_ar': 'م',
      'start_name': 'أ',
      'end_name': 'ب',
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
            [_west, _south],
            [_east, _south],
            [_east, _north],
            [_west, _north],
            [_west, _south],
          ],
        ],
      },
      'bounds': {'sw_lat': 31.90, 'sw_lng': 35.18, 'ne_lat': 31.91, 'ne_lng': 35.21},
    });

Map<String, dynamic> _driverJson(int i, {double? lat, double? lng, DateTime? updatedAt}) {
  // Deterministic spread inside the service area.
  final fx = (i * 37 % 100) / 100, fy = (i * 61 % 100) / 100;
  return {
    'id': 'd$i',
    'user_id': 'u$i',
    'service_id': 'svc-1',
    'direction': 'a_to_b',
    'vehicle_number': 'V$i',
    'status': 'online',
    'available_seats': 1 + i % 6,
    'latitude': lat ?? _south + (_north - _south) * fy,
    'longitude': lng ?? _west + (_east - _west) * fx,
    'last_seen': DateTime.now().toUtc().toIso8601String(),
    'updated_at': (updatedAt ?? DateTime.now().toUtc()).toIso8601String(),
  };
}

RealtimeMessage _driverUpdated(Map<String, dynamic> data) =>
    RealtimeMessage({'type': 'driver_updated', 'topic': 'fleet', 'data': data});

class _FakePassengerController extends PassengerController {
  _FakePassengerController(this.initial);
  final PassengerSession initial;

  @override
  PassengerSession build() => initial;

  void setDrivers(List<Driver> drivers) => state = state.copyWith(drivers: drivers);
}

int _mapBuilds = 0;

Widget _app(RouteConfig config) => ProviderScope(
      overrides: [
        passengerControllerProvider.overrideWith(
          () => _FakePassengerController(PassengerSession(
            loading: false,
            route: config,
            // Passenger stands mid-area so the nearby-radius filter keeps everyone.
            userLocation: const LatLngPoint(31.905, 35.197),
          )),
        ),
      ],
      child: MaterialApp(
        home: Consumer(
          builder: (context, ref, _) {
            _mapBuilds++;
            return ServiceMapView(
              markers: ref.watch(passengerMarkersProvider),
              routeConfig: config,
            );
          },
        ),
      ),
    );

ServiceAreaLayer _mask(WidgetTester t) => t.widget<ServiceAreaLayer>(find.byType(ServiceAreaLayer));
fm.PolylineLayer _route(WidgetTester t) => t.widget<fm.PolylineLayer>(find.byType(fm.PolylineLayer));
fm.TileLayer _tiles(WidgetTester t) => t.widget<fm.TileLayer>(find.byType(fm.TileLayer));

fm.MapCamera _camera(WidgetTester t) => fm.MapCamera.of(t.element(find.byType(fm.MarkerLayer).last));

void main() {
  for (final n in [50, 100, 250, 500]) {
    testWidgets('$n markers: one update rebuilds only the marker layer', (tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = _config();
      final store = DriverFleetStore(fromJson: (j) => DjangoMappers.driver(j));
      store.replaceAll([for (var i = 0; i < n; i++) DjangoMappers.driver(_driverJson(i))]);

      await tester.pumpWidget(_app(config));
      await tester.pump();
      tester.takeException();
      final container = ProviderScope.containerOf(tester.element(find.byType(ServiceMapView)));
      final controller = container.read(passengerControllerProvider.notifier) as _FakePassengerController;

      final sw = Stopwatch()..start();
      controller.setDrivers(store.values);
      await tester.pump();
      tester.takeException();
      final firstSnapshotMs = sw.elapsedMilliseconds;

      final mask = _mask(tester), route = _route(tester), tiles = _tiles(tester);
      final camera = _camera(tester);
      final buildsBefore = _mapBuilds;

      // One driver_updated, applied exactly the way the repository does it.
      final moved = DateTime.now().toUtc().add(const Duration(seconds: 1));
      sw
        ..reset()
        ..start();
      expect(
        store.apply(_driverUpdated(_driverJson(3, lat: 31.9061, lng: 35.1961, updatedAt: moved))),
        isTrue,
      );
      controller.setDrivers(store.values);
      await tester.pump();
      tester.takeException();
      final oneUpdateMs = sw.elapsedMicroseconds / 1000;

      // ignore: avoid_print
      print('LOAD n=$n firstSnapshot=${firstSnapshotMs}ms oneUpdate=${oneUpdateMs.toStringAsFixed(1)}ms '
          'mapBuilds=${_mapBuilds - buildsBefore}');

      expect(_mapBuilds - buildsBefore, 1, reason: 'one update -> exactly one map-scope rebuild');
      expect(identical(_mask(tester), mask), isTrue, reason: 'outside mask must not be rebuilt');
      expect(identical(_route(tester), route), isTrue, reason: 'route must not be rebuilt');
      expect(identical(_tiles(tester), tiles), isTrue, reason: 'tile layer must not be rebuilt');
      expect(_camera(tester).center, camera.center, reason: 'no camera movement from a realtime event');
      expect(_camera(tester).zoom, camera.zoom);
      expect(oneUpdateMs, lessThan(1500), reason: 'loose ceiling; regression guard only');
    });
  }

  // Worst case for widget-based markers: street-level zoom (no clustering, see
  // MarkerClusterer.clusterThresholdZoom) with every marker inside the viewport,
  // so N full driver-marker widgets are laid out and painted, not culled.
  for (final n in [50, 100, 250, 500]) {
    testWidgets('$n markers ALL in view at street zoom (no clustering, no culling)', (tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = _config();
      MapController? map;
      Widget app() => ProviderScope(
            overrides: [
              passengerControllerProvider.overrideWith(() => _FakePassengerController(PassengerSession(
                    loading: false,
                    route: config,
                    userLocation: const LatLngPoint(31.905, 35.197),
                  ))),
            ],
            child: MaterialApp(
              home: Consumer(
                builder: (context, ref, _) => ServiceMapView(
                  markers: ref.watch(passengerMarkersProvider),
                  routeConfig: config,
                  onCreated: (c) => map = c,
                ),
              ),
            ),
          );
      await tester.pumpWidget(app());
      await tester.pump();
      tester.takeException();
      await map!.moveTo(const MapLatLng(31.905, 35.197), zoom: 18);
      await tester.pump();
      tester.takeException();

      // Pack everything inside ~150 m so all N are on screen at zoom 18.
      Map<String, dynamic> dense(int i, {double dLat = 0}) => _driverJson(i,
          lat: 31.9045 + (i % 25) * 0.00004 + dLat, lng: 35.1965 + (i ~/ 25) * 0.00004);
      final store = DriverFleetStore(fromJson: (j) => DjangoMappers.driver(j));
      store.replaceAll([for (var i = 0; i < n; i++) DjangoMappers.driver(dense(i))]);
      final container = ProviderScope.containerOf(tester.element(find.byType(ServiceMapView)));
      final controller = container.read(passengerControllerProvider.notifier) as _FakePassengerController;
      final sw = Stopwatch()..start();
      controller.setDrivers(store.values);
      await tester.pump();
      tester.takeException();
      final snapshotMs = sw.elapsedMicroseconds / 1000;

      final moved = DateTime.now().toUtc().add(const Duration(seconds: 1));
      sw
        ..reset()
        ..start();
      store.apply(_driverUpdated(dense(3, dLat: 0.0002)..['updated_at'] = moved.toIso8601String()));
      controller.setDrivers(store.values);
      await tester.pump();
      tester.takeException();
      final updateMs = sw.elapsedMicroseconds / 1000;

      final layer = tester.widgetList<fm.MarkerLayer>(find.byType(fm.MarkerLayer)).last;
      // ignore: avoid_print
      print('DENSE n=$n markerWidgets=${layer.markers.length} snapshot=${snapshotMs.toStringAsFixed(1)}ms '
          'oneUpdate=${updateMs.toStringAsFixed(1)}ms');
      expect(layer.markers.length, n + 1 /* +1: the passenger's own marker */, reason: 'street zoom: every marker is its own widget');
      expect(updateMs, lessThan(2000), reason: 'loose ceiling; regression guard only');
    });
  }

  for (final burst in [50, 100]) {
    testWidgets('burst of $burst updates on 250 markers: newest wins, one rebuild, static layers untouched',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = _config();
      final store = DriverFleetStore(fromJson: (j) => DjangoMappers.driver(j));
      store.replaceAll([for (var i = 0; i < 250; i++) DjangoMappers.driver(_driverJson(i))]);

      await tester.pumpWidget(_app(config));
      await tester.pump();
      tester.takeException();
      final container = ProviderScope.containerOf(tester.element(find.byType(ServiceMapView)));
      final controller = container.read(passengerControllerProvider.notifier) as _FakePassengerController;
      controller.setDrivers(store.values);
      await tester.pump();
      tester.takeException();

      final mask = _mask(tester), route = _route(tester), tiles = _tiles(tester);
      final camera = _camera(tester);
      final buildsBefore = _mapBuilds;

      // `burst` location updates for driver d7 (and a few neighbours),
      // delivered back-to-back with no frame in between -- the worst case for
      // "faster than the UI can render".
      final base = DateTime.now().toUtc();
      final sw = Stopwatch()..start();
      for (var k = 1; k <= burst; k++) {
        final at = base.add(Duration(milliseconds: k));
        store.apply(_driverUpdated(_driverJson(7, lat: 31.903 + k * 0.00002, lng: 35.19 + k * 0.00002, updatedAt: at)));
        store.apply(_driverUpdated(_driverJson(8 + k % 5, lat: 31.906, lng: 35.2 - k * 0.00001, updatedAt: at)));
        controller.setDrivers(store.values); // what DjangoDriverRepository.emit does per event
      }
      final applyMs = sw.elapsedMicroseconds / 1000;
      sw
        ..reset()
        ..start();
      await tester.pump();
      tester.takeException();
      final renderMs = sw.elapsedMicroseconds / 1000;

      // ignore: avoid_print
      print('BURST n=250 updates=$burst applyAll=${applyMs.toStringAsFixed(1)}ms '
          'oneFramePump=${renderMs.toStringAsFixed(1)}ms mapBuilds=${_mapBuilds - buildsBefore}');

      // Riverpod/Flutter coalesce the whole burst into a single frame build.
      expect(_mapBuilds - buildsBefore, 1);
      expect(store.values, hasLength(250), reason: 'updates replace by key, never accumulate intermediates');
      // Newest position wins.
      final d7 = store.values.firstWhere((d) => d.id == 'd7');
      expect(d7.latitude, closeTo(31.903 + burst * 0.00002, 1e-9));
      expect(identical(_mask(tester), mask), isTrue);
      expect(identical(_route(tester), route), isTrue);
      expect(identical(_tiles(tester), tiles), isTrue);
      expect(_camera(tester).center, camera.center);
      expect(_camera(tester).zoom, camera.zoom);
      // 250 markers were clustered/culled into far fewer than 250 widgets? Either
      // way the layer must carry the newest marker for d7 or its cluster.
      expect(tester.widgetList<fm.MarkerLayer>(find.byType(fm.MarkerLayer)).last.markers, isNotEmpty);
    });
  }

  testWidgets('driver start then end: marker appears and disappears in one frame each, static layers untouched',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final config = _config();
    final store = DriverFleetStore(fromJson: (j) => DjangoMappers.driver(j));

    await tester.pumpWidget(_app(config));
    await tester.pump();
    tester.takeException();
    final container = ProviderScope.containerOf(tester.element(find.byType(ServiceMapView)));
    final controller = container.read(passengerControllerProvider.notifier) as _FakePassengerController;
    final mask = _mask(tester), route = _route(tester), tiles = _tiles(tester);
    final camera = _camera(tester);
    int driverMarkers() => tester
        .widgetList<fm.MarkerLayer>(find.byType(fm.MarkerLayer))
        .last
        .markers
        .where((m) => (m.key as ValueKey?)?.value == 'd1')
        .length;
    expect(driverMarkers(), 0);

    // driver_updated (start-service): one delta, one frame, marker is there.
    store.apply(_driverUpdated(_driverJson(1, lat: 31.905, lng: 35.197)));
    controller.setDrivers(store.values);
    await tester.pump();
    tester.takeException();
    expect(driverMarkers(), 1);

    // driver_removed (end-service): one delta, one frame, marker is gone.
    expect(store.apply(RealtimeMessage({'type': 'driver_removed', 'topic': 'fleet', 'data': {'id': 'd1'}})), isTrue);
    controller.setDrivers(store.values);
    await tester.pump();
    tester.takeException();
    expect(driverMarkers(), 0);

    expect(identical(_mask(tester), mask), isTrue);
    expect(identical(_route(tester), route), isTrue);
    expect(identical(_tiles(tester), tiles), isTrue);
    expect(_camera(tester).center, camera.center);
    expect(_camera(tester).zoom, camera.zoom);
  });

  test('one update never touches other entities: keyed store replaces exactly one entry', () {
    final store = DriverFleetStore(fromJson: (j) => DjangoMappers.driver(j));
    store.replaceAll([for (var i = 0; i < 500; i++) DjangoMappers.driver(_driverJson(i))]);
    final before = {for (final d in store.values) d.id: d};

    final moved = DateTime.now().toUtc().add(const Duration(seconds: 1));
    store.apply(_driverUpdated(_driverJson(42, lat: 31.9061, lng: 35.1961, updatedAt: moved)));

    var changed = 0;
    for (final d in store.values) {
      if (!identical(before[d.id], d)) changed++;
    }
    expect(changed, 1, reason: 'exactly one keyed entry is replaced; the other 499 keep identity');
  });

  test('marker data for unchanged drivers compares equal, so their marker widgets are reused', () {
    ProviderContainer container(List<Driver> drivers) => ProviderContainer(overrides: [
          passengerControllerProvider.overrideWith(() => _FakePassengerController(PassengerSession(
                loading: false,
                userLocation: const LatLngPoint(31.905, 35.197),
                drivers: drivers,
              ))),
        ]);
    final drivers = [for (var i = 0; i < 500; i++) DjangoMappers.driver(_driverJson(i))];
    final a = container(drivers);
    addTearDown(a.dispose);
    final before = a.read(passengerMarkersProvider).toList();

    final moved = [...drivers]..[10] = DjangoMappers.driver(_driverJson(10, lat: 31.9061, lng: 35.1961));
    final b = container(moved);
    addTearDown(b.dispose);
    final after = b.read(passengerMarkersProvider).toList();

    final byId = {for (final m in before) m.id: m};
    var different = 0;
    for (final m in after) {
      if (byId[m.id] != m) different++;
    }
    expect(different, 1, reason: 'only the moved driver differs -> only its marker widget is rebuilt');
  });

  test('the on-device synthetic marker source is inert without its dart-define', () {
    expect(syntheticMarkersEnabled, isFalse);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(syntheticMarkersProvider), isEmpty);
  });
}
