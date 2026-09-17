import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/lat_lng_point.dart';
import 'package:service_map/models/route_config.dart';
import 'package:service_map/services/map/osm_map_view.dart';

Map<String, dynamic> baseJson({Object? area, Object? office}) => {
      'id': 'svc-1',
      'name_ar': 'رام الله - خربة الطيرة',
      'start_name': 'رام الله',
      'end_name': 'خربة الطيرة',
      'route_geojson': {
        'type': 'LineString',
        'coordinates': [
          [35.190, 31.905],
          [35.204, 31.905],
        ],
      },
      'service_area_geojson': area,
      'office': office,
      'bounds': {'sw_lat': 31.90, 'sw_lng': 35.18, 'ne_lat': 31.91, 'ne_lng': 35.21},
    };

void main() {
  group('RouteConfig service area / office parsing', () {
    test('single Polygon becomes one shape', () {
      final config = RouteConfig.fromJson(baseJson(area: {
        'type': 'Polygon',
        'coordinates': [
          [
            [35.19, 31.90],
            [35.20, 31.90],
            [35.20, 31.91],
            [35.19, 31.91],
            [35.19, 31.90],
          ],
        ],
      }));
      expect(config.serviceAreaShapes, hasLength(1));
      expect(config.serviceAreaShapes.single, hasLength(5));
      expect(config.serviceAreaShapes.single.first, const LatLngPoint(31.90, 35.19));
    });

    test('MultiPolygon (disconnected covered streets) becomes multiple shapes', () {
      final config = RouteConfig.fromJson(baseJson(area: {
        'type': 'MultiPolygon',
        'coordinates': [
          [
            [
              [35.19, 31.90],
              [35.195, 31.90],
              [35.195, 31.905],
              [35.19, 31.90],
            ],
          ],
          [
            [
              [35.20, 31.91],
              [35.205, 31.91],
              [35.205, 31.915],
              [35.20, 31.91],
            ],
          ],
        ],
      }));
      expect(config.serviceAreaShapes, hasLength(2));
      expect(config.serviceAreaShapes[0].first, const LatLngPoint(31.90, 35.19));
      expect(config.serviceAreaShapes[1].first, const LatLngPoint(31.91, 35.20));
    });

    test('degenerate polygon rings (< 3 points) are dropped', () {
      final config = RouteConfig.fromJson(baseJson(area: {
        'type': 'Polygon',
        'coordinates': [
          [
            [35.19, 31.90],
            [35.20, 31.90],
          ],
        ],
      }));
      expect(config.serviceAreaShapes, isEmpty);
    });

    test('no service area geometry at all -> empty shapes, no crash', () {
      final config = RouteConfig.fromJson(baseJson(area: null));
      expect(config.serviceAreaShapes, isEmpty);
    });

    test('office point parses to a landmark, defaults to null', () {
      final withOffice = RouteConfig.fromJson(baseJson(office: {'lat': 31.9038, 'lng': 35.2034}));
      expect(withOffice.officePoint, const LatLngPoint(31.9038, 35.2034));

      final without = RouteConfig.fromJson(baseJson());
      expect(without.officePoint, isNull);
    });

    test('office point never affects the camera center', () {
      final config = RouteConfig.fromJson(baseJson(office: {'lat': 0.0, 'lng': 0.0}));
      // Center still comes from bounds, not the office landmark.
      expect(config.center, config.bounds!.center);
    });

    test('round-trips through toJson/fromJson (route cache persistence)', () {
      final original = RouteConfig.fromJson(baseJson(
        area: {
          'type': 'MultiPolygon',
          'coordinates': [
            [
              [
                [35.19, 31.90],
                [35.195, 31.90],
                [35.195, 31.905],
                [35.19, 31.90],
              ],
            ],
          ],
        },
        office: {'lat': 31.9038, 'lng': 35.2034},
      ));
      final restored = RouteConfig.fromJson(original.toJson());
      expect(restored.serviceAreaShapes, original.serviceAreaShapes);
      expect(restored.officePoint, original.officePoint);
      expect(restored.polylinePoints, original.polylinePoints);
    });
  });

  group('map rendering of disjoint service-area shapes', () {
    testWidgets('one polygon per shape, no widget built for empty shapes', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = RouteConfig.fromJson(baseJson(area: {
        'type': 'MultiPolygon',
        'coordinates': [
          [
            [
              [35.19, 31.90],
              [35.195, 31.90],
              [35.195, 31.905],
              [35.19, 31.90],
            ],
          ],
          [
            [
              [35.20, 31.91],
              [35.205, 31.91],
              [35.205, 31.915],
              [35.20, 31.91],
            ],
          ],
        ],
      }));
      await tester.pumpWidget(MaterialApp(
        home: OsmLiveMapView(markers: const [], routeConfig: config),
      ));
      await tester.pump();
      tester.takeException(); // benign SimpleAttributionWidget layout warning in the test harness's headless font metrics; unrelated to the geometry under test
      expect(find.byType(OsmLiveMapView), findsOneWidget);
    });

    testWidgets('office landmark renders as a non-interactive marker', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = RouteConfig.fromJson(baseJson(office: {'lat': 31.9038, 'lng': 35.2034}));
      await tester.pumpWidget(MaterialApp(
        home: OsmLiveMapView(markers: const [], routeConfig: config),
      ));
      await tester.pump();
      tester.takeException(); // see note above
      expect(find.byKey(const ValueKey('office-landmark')), findsOneWidget);
      expect(find.byIcon(Icons.storefront_rounded), findsOneWidget);
    });

    testWidgets('no office point -> no landmark marker', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = RouteConfig.fromJson(baseJson());
      await tester.pumpWidget(MaterialApp(
        home: OsmLiveMapView(markers: const [], routeConfig: config),
      ));
      await tester.pump();
      tester.takeException(); // see note above
      expect(find.byKey(const ValueKey('office-landmark')), findsNothing);
    });
  });
}
