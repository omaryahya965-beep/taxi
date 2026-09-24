// Mobile performance regression guard: rebuilding OsmLiveMapView for an
// unrelated reason (a GPS tick, a realtime marker delta) must not reconstruct
// the static geometry layers (service-area bubble, outside-area mask, route
// polyline, office marker). A fresh widget instance on every build would
// clear flutter_map's own per-layer projection/simplification cache (see
// osm_map_view.dart's field-level comment), which is the dominant cost
// behind pan/zoom jank on Android. See docs/MAPS_AND_GEO.md "Mobile
// performance".
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/route_config.dart';
import 'package:service_map/services/map/service_area_layer.dart';
import 'package:service_map/services/map/map_models.dart';
import 'package:service_map/services/map/osm_map_view.dart';

RouteConfig _areaConfig() => RouteConfig.fromJson({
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

void main() {
  testWidgets('static geometry layer widgets are stable across unrelated rebuilds', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final config = _areaConfig();

    Widget build(List<MapMarkerData> markers) => MaterialApp(
          home: OsmLiveMapView(markers: markers, routeConfig: config),
        );

    await tester.pumpWidget(build(const []));
    await tester.pump();
    tester.takeException(); // benign attribution-widget layout warning in the headless harness

    ServiceAreaLayer maskBefore() =>
        tester.widget<ServiceAreaLayer>(find.byType(ServiceAreaLayer));
    final before = maskBefore();

    // Simulate an unrelated rebuild -- e.g. a realtime marker delta -- by
    // rebuilding with a changed markers list but the *same* RouteConfig
    // instance (identical() is what `_refreshServiceLayers` checks).
    await tester.pumpWidget(build([
      const MapMarkerData(
        id: 'd1',
        position: MapLatLng(31.905, 35.197),
        kind: MapMarkerKind.driver,
      ),
    ]));
    await tester.pump();
    tester.takeException();

    final after = maskBefore();

    // Same RouteConfig -> the outside-mask ServiceAreaLayer widget instance must
    // be the exact object reused, not a freshly constructed equal one.
    expect(identical(before, after), isTrue,
        reason: 'reconstructing static layers on every unrelated rebuild defeats '
            "flutter_map's internal simplification cache and causes pan/zoom jank");
  });

  testWidgets('an initial snapshot populating many markers at once does not rebuild static layers', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final config = _areaConfig();

    Widget build(List<MapMarkerData> markers) => MaterialApp(
          home: OsmLiveMapView(markers: markers, routeConfig: config),
        );

    // Empty snapshot first (e.g. before the REST snapshot resolves).
    await tester.pumpWidget(build(const []));
    await tester.pump();
    tester.takeException();
    final before = tester.widget<ServiceAreaLayer>(find.byType(ServiceAreaLayer));

    // The REST snapshot then arrives all at once with several markers -- this
    // must be a single rebuild carrying the full marker list, and it must
    // not disturb the static geometry layers either.
    final snapshot = [
      for (var i = 0; i < 12; i++)
        MapMarkerData(
          id: 'd$i',
          position: MapLatLng(31.905 + i * 0.0005, 35.197 + i * 0.0005),
          kind: MapMarkerKind.driver,
        ),
    ];
    await tester.pumpWidget(build(snapshot));
    await tester.pump();
    tester.takeException();
    final after = tester.widget<ServiceAreaLayer>(find.byType(ServiceAreaLayer));

    expect(identical(before, after), isTrue);
    // Clustering may merge nearby markers into fewer visual pins -- the point
    // here is only that the snapshot rendered *something* without disturbing
    // the static layers, not the exact marker/cluster count.
    final markerLayer = tester.widgetList<fm.MarkerLayer>(find.byType(fm.MarkerLayer)).last;
    expect(markerLayer.markers, isNotEmpty);
  });

  testWidgets('an "أنا جاي" badge appearing/disappearing changes markers only, never the static layers', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final config = _areaConfig();
    Widget build(MarkerBadge? badge) => MaterialApp(
          home: OsmLiveMapView(
            markers: [
              MapMarkerData(id: 'd1', position: const MapLatLng(31.905, 35.197), kind: MapMarkerKind.driver, badge: badge),
              const MapMarkerData(id: 'd2', position: MapLatLng(31.906, 35.198), kind: MapMarkerKind.driver),
            ],
            routeConfig: config,
          ),
        );

    await tester.pumpWidget(build(null));
    await tester.pump();
    tester.takeException();
    final mask = tester.widget<ServiceAreaLayer>(find.byType(ServiceAreaLayer));
    final route = tester.widget<fm.PolylineLayer>(find.byType(fm.PolylineLayer));
    final tiles = tester.widget<fm.TileLayer>(find.byType(fm.TileLayer));

    for (final badge in [MarkerBadge.coming, null]) {
      await tester.pumpWidget(build(badge));
      await tester.pump();
      tester.takeException();
      expect(identical(tester.widget<ServiceAreaLayer>(find.byType(ServiceAreaLayer)), mask), isTrue);
      expect(identical(tester.widget<fm.PolylineLayer>(find.byType(fm.PolylineLayer)), route), isTrue);
      expect(identical(tester.widget<fm.TileLayer>(find.byType(fm.TileLayer)), tiles), isTrue);
    }
  });
}
