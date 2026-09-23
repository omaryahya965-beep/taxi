// Map-engine wiring for pickup-location selection: tapping empty map
// background calls `onMapTap` with the tapped point, and dragging the
// pickup-selection marker calls `onMarkerDrag` with its new position on every
// move. Both are the mechanisms the passenger provider's
// `updatePickupSelection` is driven by (see pickup_location_test.dart for the
// state-level behaviour); this file only checks the gesture plumbing itself.
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/models/route_config.dart';
import 'package:service_map/services/map/map_models.dart';
import 'package:service_map/services/map/osm_map_view.dart';

RouteConfig _config() => RouteConfig.fromJson({
      'id': 'svc-1',
      'name_ar': 'م',
      'start_name': 'أ',
      'end_name': 'ب',
      'bounds': {'sw_lat': 31.895, 'sw_lng': 35.195, 'ne_lat': 31.905, 'ne_lng': 35.205},
    });

void main() {
  testWidgets('tapping empty map background reports the tapped point', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    MapLatLng? tapped;

    await tester.pumpWidget(MaterialApp(
      home: OsmLiveMapView(
        markers: const [
          MapMarkerData(
            id: kPickupSelectionMarkerId,
            position: MapLatLng(31.900, 35.200),
            kind: MapMarkerKind.pickupSelection,
          ),
        ],
        routeConfig: _config(),
        onMapTap: (p) => tapped = p,
      ),
    ));
    await tester.pump();
    tester.takeException(); // benign attribution-widget layout warning

    // Tap well away from the marker itself so the background (not the
    // marker's own GestureDetector) receives it.
    final mapRect = tester.getRect(find.byType(OsmLiveMapView));
    await tester.tapAt(mapRect.topLeft + const Offset(20, 20));
    // flutter_map briefly holds a single tap to disambiguate it from a
    // double-tap-to-zoom before firing onTap.
    await tester.pump(const Duration(milliseconds: 350));

    expect(tapped, isNotNull, reason: 'onMapTap must fire for a background tap');
  });

  testWidgets('dragging the pickup marker reports its new position repeatedly', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final drags = <MapLatLng>[];

    await tester.pumpWidget(MaterialApp(
      home: OsmLiveMapView(
        markers: const [
          MapMarkerData(
            id: kPickupSelectionMarkerId,
            position: MapLatLng(31.900, 35.200),
            kind: MapMarkerKind.pickupSelection,
          ),
        ],
        routeConfig: _config(),
        draggableMarkerId: kPickupSelectionMarkerId,
        onMarkerDrag: drags.add,
      ),
    ));
    await tester.pump();
    tester.takeException();

    // The pickup marker renders a unique icon (Icons.hail_rounded);
    // locate it rather than relying on flutter_map's internal Marker widget
    // structure.
    final markerIcon = find.byIcon(Icons.hail_rounded);
    expect(markerIcon, findsOneWidget);

    // A long press (held still past the timeout) reliably wins the gesture
    // arena against the map's own pan recognizer -- see the comment on
    // OsmLiveMapView's draggable marker branch for why a plain touch-drag
    // cannot be used here.
    final gesture = await tester.startGesture(tester.getCenter(markerIcon));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.moveBy(const Offset(30, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(30, 30));
    await tester.pump();
    await gesture.up();
    await tester.pump();

    expect(drags.length, greaterThanOrEqualTo(2), reason: 'every long-press-move step should report a new position');
    expect(drags.toSet().length, drags.length, reason: 'each move should land at a different point');
  });

  testWidgets('a non-draggable pickup marker ignores drag gestures', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var dragCalls = 0;

    await tester.pumpWidget(MaterialApp(
      home: OsmLiveMapView(
        markers: const [
          MapMarkerData(
            id: kPickupSelectionMarkerId,
            position: MapLatLng(31.900, 35.200),
            kind: MapMarkerKind.pickupSelection,
          ),
        ],
        routeConfig: _config(),
        // draggableMarkerId intentionally omitted -- selection already closed.
        onMarkerDrag: (_) => dragCalls++,
      ),
    ));
    await tester.pump();
    tester.takeException();

    final markerIcon = find.byIcon(Icons.hail_rounded);
    final gesture = await tester.startGesture(tester.getCenter(markerIcon));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.moveBy(const Offset(30, 30));
    await tester.pump();
    await gesture.up();

    expect(dragCalls, 0);
  });
}
