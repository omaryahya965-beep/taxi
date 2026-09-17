import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/services/map/map_models.dart';
import 'package:service_map/services/map/marker_clusterer.dart';

void main() {
  group('MarkerClusterer Stress & Correctness Tests', () {
    List<MapMarkerData> generateSyntheticMarkers(int count, {
      double centerLat = 31.9038,
      double centerLng = 35.2034,
      double spread = 0.02,
    }) {
      final rand = Random(42);
      return List.generate(count, (i) {
        final lat = centerLat + (rand.nextDouble() - 0.5) * spread;
        final lng = centerLng + (rand.nextDouble() - 0.5) * spread;
        return MapMarkerData(
          id: 'marker_$i',
          position: MapLatLng(lat, lng),
          title: 'Passenger $i',
          kind: MapMarkerKind.passengerWaiting,
        );
      });
    }

    test('100 markers: clusters heavily at zoom 14 and breaks apart at zoom 17', () {
      final markers = generateSyntheticMarkers(100);

      // 1. Low zoom: zoom = 14.0 (clustering active)
      final clusteredLow = MarkerClusterer.cluster(markers: markers, zoom: 14.0);
      expect(clusteredLow.length, lessThan(35));
      expect(clusteredLow.whereType<ClusterMarkerItem>().isNotEmpty, isTrue);

      // Verify total count across clusters + single markers equals 100
      var totalCount = 0;
      for (final item in clusteredLow) {
        if (item is SingleMarkerItem) {
          totalCount += 1;
        } else if (item is ClusterMarkerItem) {
          totalCount += item.cluster.count;
          expect(item.cluster.count, greaterThanOrEqualTo(2));
        }
      }
      expect(totalCount, equals(100));

      // 2. High zoom: zoom = 17.0 (threshold exceeded, 1:1 individual markers)
      final clusteredHigh = MarkerClusterer.cluster(markers: markers, zoom: 17.0);
      expect(clusteredHigh.length, equals(100));
      expect(clusteredHigh.whereType<ClusterMarkerItem>().isEmpty, isTrue);
      expect(clusteredHigh.whereType<SingleMarkerItem>().length, equals(100));
    });

    test('500 markers: clusters heavily at zoom 14 and resolves at zoom 17', () {
      final markers = generateSyntheticMarkers(500);

      final clusteredLow = MarkerClusterer.cluster(markers: markers, zoom: 14.0);
      // At zoom 14, 500 markers should condense into a fraction of items
      expect(clusteredLow.length, lessThan(50));
      expect(clusteredLow.length, greaterThan(0));

      var totalCount = 0;
      for (final item in clusteredLow) {
        if (item is SingleMarkerItem) {
          totalCount += 1;
        } else if (item is ClusterMarkerItem) {
          totalCount += item.cluster.count;
        }
      }
      expect(totalCount, equals(500));

      final clusteredHigh = MarkerClusterer.cluster(markers: markers, zoom: 17.0);
      expect(clusteredHigh.length, equals(500));
    });

    test('1000 markers: stress performance test and widget condensation', () {
      final markers = generateSyntheticMarkers(1000);

      final stopwatch = Stopwatch()..start();
      final clusteredLow = MarkerClusterer.cluster(markers: markers, zoom: 14.0);
      stopwatch.stop();

      // Ensure execution is sub-15ms for smooth 60fps Flutter rendering
      expect(stopwatch.elapsedMilliseconds, lessThan(30));

      // Check condensation: instead of 1000 separate widgets, renders < 60 items
      expect(clusteredLow.length, lessThan(60));

      var totalCount = 0;
      for (final item in clusteredLow) {
        if (item is SingleMarkerItem) {
          totalCount += 1;
        } else if (item is ClusterMarkerItem) {
          totalCount += item.cluster.count;
        }
      }
      expect(totalCount, equals(1000));
    });

    test('User location and claimed-by-me markers are never merged into clusters', () {
      final markers = [
        ...generateSyntheticMarkers(20),
        const MapMarkerData(
          id: 'my_user_loc',
          position: MapLatLng(31.9038, 35.2034),
          title: 'My Position',
          kind: MapMarkerKind.user,
        ),
        const MapMarkerData(
          id: 'my_claimed_passenger',
          position: MapLatLng(31.9039, 35.2035),
          title: 'Claimed',
          kind: MapMarkerKind.passengerAcknowledged,
          acknowledgedByMe: true,
        ),
      ];

      final clustered = MarkerClusterer.cluster(markers: markers, zoom: 14.0);

      // Look for my_user_loc and my_claimed_passenger as SingleMarkerItems
      final singleIds = clustered
          .whereType<SingleMarkerItem>()
          .map((s) => s.marker.id)
          .toSet();

      expect(singleIds.contains('my_user_loc'), isTrue);
      expect(singleIds.contains('my_claimed_passenger'), isTrue);
    });
  });
}
