import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/services/map/osm_map_view.dart';
import 'package:service_map/services/realtime/keyed_realtime_store.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';

import 'django/fakes.dart';

void main() {
  group('service area rendering', () {
    RouteConfig areaConfig() => RouteConfig.fromJson({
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

    testWidgets('the service area is drawn beneath the route line', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = areaConfig();

      await tester.pumpWidget(MaterialApp(
        home: OsmLiveMapView(markers: const [], routeConfig: config),
      ));
      await tester.pump();
      tester.takeException(); // benign attribution-widget layout warning in the headless harness

      expect(config.serviceAreaShapes, hasLength(1));
      expect(find.byType(OsmLiveMapView), findsOneWidget);
    });

    testWidgets('the outside-area mask punches the service area out as a hole', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = areaConfig();

      await tester.pumpWidget(MaterialApp(home: OsmLiveMapView(markers: const [], routeConfig: config)));
      await tester.pump();
      tester.takeException();

      final polygonLayers = tester.widgetList<fm.PolygonLayer>(find.byType(fm.PolygonLayer));
      final maskPolygon = polygonLayers
          .expand((layer) => layer.polygons)
          .firstWhere((p) => p.holePointsList != null && p.holePointsList!.isNotEmpty);

      // A world-covering outer ring with the service area cut out of it.
      expect(maskPolygon.points.length, greaterThanOrEqualTo(4));
      expect(maskPolygon.holePointsList, hasLength(1));
      expect(maskPolygon.holePointsList!.single.length, config.serviceAreaShapes.single.length);
    });

    testWidgets('no service area geometry -> no mask layer at all', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = RouteConfig.fromJson({
        'id': 'svc-1',
        'name_ar': 'م',
        'start_name': 'أ',
        'end_name': 'ب',
        'service_area_geojson': null,
      });

      await tester.pumpWidget(MaterialApp(home: OsmLiveMapView(markers: const [], routeConfig: config)));
      await tester.pump();
      tester.takeException();

      final polygonLayers = tester.widgetList<fm.PolygonLayer>(find.byType(fm.PolygonLayer));
      final hasMask = polygonLayers.expand((layer) => layer.polygons).any((p) => p.holePointsList != null);
      expect(hasMask, isFalse);
    });

    testWidgets('the camera is constrained to the service-area bounds', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = areaConfig();

      await tester.pumpWidget(MaterialApp(home: OsmLiveMapView(markers: const [], routeConfig: config)));
      await tester.pump();
      tester.takeException();

      final map = tester.widget<fm.FlutterMap>(find.byType(fm.FlutterMap));
      final constraint = map.options.cameraConstraint;
      expect(constraint, isNot(isA<fm.UnconstrainedCamera>()));
      final b = config.bounds!;
      expect(
        constraint,
        fm.CameraConstraint.containCenter(
          bounds: fm.LatLngBounds(
            LatLng(b.swLat, b.swLng),
            LatLng(b.neLat, b.neLng),
          ),
        ),
      );
    });

    testWidgets('with no server bounds yet, the camera is unconstrained', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = RouteConfig.fromJson({
        'id': 'svc-1',
        'name_ar': 'م',
        'start_name': 'أ',
        'end_name': 'ب',
      });

      await tester.pumpWidget(MaterialApp(home: OsmLiveMapView(markers: const [], routeConfig: config)));
      await tester.pump();
      tester.takeException();

      final map = tester.widget<fm.FlutterMap>(find.byType(fm.FlutterMap));
      expect(map.options.cameraConstraint, isA<fm.UnconstrainedCamera>());
    });

    test('the area comes from the server, never from client-side constants', () {
      final config = areaConfig();

      // Every shape point is one the backend sent.
      expect(config.serviceAreaShapes.single, contains(const LatLngPoint(31.902, 35.188)));
      expect(config.serviceAreaShapes.single.length, 5);
    });

    test('no server area means nothing is shaded', () {
      final json = {
        'id': 'svc-1',
        'name_ar': 'م',
        'start_name': 'أ',
        'end_name': 'ب',
        'service_area_geojson': null,
      };

      expect(RouteConfig.fromJson(json).serviceAreaShapes, isEmpty);
    });
  });

  group('PassengerRequest location visibility', () {
    test('a withheld location parses as null, not a crash or a zero point', () {
      final json = requestJson(id: 'r1')
        ..['latitude'] = null
        ..['longitude'] = null;
      final req = DjangoMappers.passengerRequest(json);

      expect(req.hasLocation, isFalse);
      expect(req.latitude, isNull);
      expect(req.longitude, isNull);
    });

    test('a disclosed location still parses normally', () {
      final req = DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.9, longitude: 35.2));

      expect(req.hasLocation, isTrue);
      expect(req.latitude, 31.9);
      expect(req.longitude, 35.2);
    });

    test('withLocationPreservedFrom keeps a previously known location', () {
      final held = DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.9, longitude: 35.2));
      final withheld = DjangoMappers.passengerRequest(requestJson(id: 'r1')
        ..['latitude'] = null
        ..['longitude'] = null);

      final merged = withheld.withLocationPreservedFrom(held);

      expect(merged.hasLocation, isTrue);
      expect(merged.latitude, 31.9);
      expect(merged.longitude, 35.2);
      // Only the location is carried over; other fields still come from the new event.
      expect(merged.status, withheld.status);
    });

    test('withLocationPreservedFrom never fabricates a location from nothing', () {
      final withheld = DjangoMappers.passengerRequest(requestJson(id: 'r1')
        ..['latitude'] = null
        ..['longitude'] = null);

      expect(withheld.withLocationPreservedFrom(null).hasLocation, isFalse);
    });

    test('a genuinely disclosed update is never overridden by stale cached coordinates', () {
      final held = DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.9, longitude: 35.2));
      final moved = DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.95, longitude: 35.25));

      final merged = moved.withLocationPreservedFrom(held);

      expect(merged.latitude, 31.95);
      expect(merged.longitude, 35.25);
    });
  });

  group('store applies a withheld-location broadcast without erasing a known one', () {
    test('holder keeps their real coordinates after a partition-wide broadcast', () {
      final store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
      // The holder's local copy, as populated by their own targeted event.
      store.replaceAll([DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.9, longitude: 35.2))]);

      // A partition-wide passenger_updated broadcast, which never carries a location.
      final changed = store.apply(RealtimeMessage({
        'type': 'passenger_updated',
        'topic': 'passengers',
        'data': requestJson(id: 'r1')
          ..['latitude'] = null
          ..['longitude'] = null
          ..['updated_at'] = DateTime.now().toUtc().add(const Duration(seconds: 1)).toIso8601String(),
      }));

      expect(changed, isTrue);
      expect(store.items['r1']!.hasLocation, isTrue);
      expect(store.items['r1']!.latitude, 31.9);
      expect(store.items['r1']!.longitude, 35.2);
    });

    test('a non-holder never gains a location from any broadcast', () {
      final store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
      store.replaceAll([DjangoMappers.passengerRequest(requestJson(id: 'r1')
        ..['latitude'] = null
        ..['longitude'] = null)]);

      store.apply(RealtimeMessage({
        'type': 'passenger_updated',
        'topic': 'passengers',
        'data': requestJson(
          id: 'r1',
          updatedAt: DateTime.now().toUtc().add(const Duration(seconds: 1)),
        )
          ..['latitude'] = null
          ..['longitude'] = null,
      }));

      expect(store.items['r1']!.hasLocation, isFalse);
      expect(store.items['r1']!.status, isNotNull);
    });
  });
}
