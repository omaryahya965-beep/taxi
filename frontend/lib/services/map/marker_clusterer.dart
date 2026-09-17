import 'dart:math';

import 'map_models.dart';

class MapMarkerCluster {
  const MapMarkerCluster({
    required this.id,
    required this.position,
    required this.count,
    required this.markers,
  });

  final String id;
  final MapLatLng position;
  final int count;
  final List<MapMarkerData> markers;
}

sealed class ClusterableItem {
  const ClusterableItem();
}

class SingleMarkerItem extends ClusterableItem {
  const SingleMarkerItem(this.marker);
  final MapMarkerData marker;
}

class ClusterMarkerItem extends ClusterableItem {
  const ClusterMarkerItem(this.cluster);
  final MapMarkerCluster cluster;
}

class MarkerClusterer {
  MarkerClusterer._();

  static const double clusterThresholdZoom = 16.5;
  static const double minClusterSize = 2;
  static const int minMarkersToCluster = 11;

  /// Whether the clustering result can change with zoom for this many markers.
  static bool dependsOnZoom(int markerCount) => markerCount >= minMarkersToCluster;

  /// Clusters markers based on grid approximation at current zoom.
  /// User markers and active claims are kept isolated for high visibility.
  static List<ClusterableItem> cluster({
    required List<MapMarkerData> markers,
    required double zoom,
    double clusterRadiusPixels = 50.0,
  }) {
    if (markers.isEmpty) return const [];
    if (zoom >= clusterThresholdZoom || !dependsOnZoom(markers.length)) {
      return markers.map((m) => SingleMarkerItem(m)).toList(growable: false);
    }

    // World dimension at zoom in pixels = 256 * 2^zoom
    // Grid cell dimension in degrees:
    final scale = 256.0 * pow(2.0, zoom);
    final degreePerPixel = 360.0 / scale;
    final gridCellDeg = clusterRadiusPixels * degreePerPixel;

    final grid = <String, List<MapMarkerData>>{};
    final isolated = <ClusterableItem>[];

    for (final m in markers) {
      // Keep user location and claimed-by-me markers standalone
      if (m.kind == MapMarkerKind.user || m.acknowledgedByMe) {
        isolated.add(SingleMarkerItem(m));
        continue;
      }

      final cellX = (m.position.longitude / gridCellDeg).floor();
      final cellY = (m.position.latitude / gridCellDeg).floor();
      final key = '$cellX:$cellY';

      grid.putIfAbsent(key, () => <MapMarkerData>[]).add(m);
    }

    final results = <ClusterableItem>[...isolated];

    grid.forEach((key, items) {
      if (items.length < minClusterSize) {
        for (final item in items) {
          results.add(SingleMarkerItem(item));
        }
      } else {
        // Calculate centroid
        var sumLat = 0.0;
        var sumLng = 0.0;
        for (final item in items) {
          sumLat += item.position.latitude;
          sumLng += item.position.longitude;
        }
        final center = MapLatLng(
          sumLat / items.length,
          sumLng / items.length,
        );

        results.add(
          ClusterMarkerItem(
            MapMarkerCluster(
              id: 'cluster_$key',
              position: center,
              count: items.length,
              markers: items,
            ),
          ),
        );
      }
    });

    return results;
  }
}
