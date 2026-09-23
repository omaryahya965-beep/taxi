import 'package:flutter/material.dart';

import '../../models/route_config.dart';
import 'map_controller.dart';
import 'map_models.dart';
import 'osm_map_view.dart';

/// The single map engine shared by passenger and driver dashboards
/// (OpenStreetMap tiles via flutter_map). Both get the same RouteConfig
/// (service route, service area, bounds, zooms); only overlays differ.
class ServiceMapView extends StatelessWidget {
  const ServiceMapView({
    super.key,
    required this.markers,
    this.routeConfig,
    this.userLocation,
    this.onMarkerTap,
    this.onCreated,
    this.onUserGesture,
    this.onMapTap,
    this.draggableMarkerId,
    this.onMarkerDrag,
  });

  final List<MapMarkerData> markers;
  final RouteConfig? routeConfig;
  final MapLatLng? userLocation;
  final ValueChanged<MapMarkerData>? onMarkerTap;
  final ValueChanged<MapController>? onCreated;
  final VoidCallback? onUserGesture;

  /// Tap on empty map background -- used for pickup-location selection.
  final ValueChanged<MapLatLng>? onMapTap;

  /// Id of the one marker (from [markers]) that can be dragged, if any.
  final String? draggableMarkerId;
  final ValueChanged<MapLatLng>? onMarkerDrag;

  @override
  Widget build(BuildContext context) {
    // OsmLiveMapView already provides the map's RepaintBoundary and
    // Directionality; wrapping them again here only added a second layer.
    return SizedBox.expand(
      child: OsmLiveMapView(
        markers: markers,
        routeConfig: routeConfig,
        userLocation: userLocation,
        onMarkerTap: onMarkerTap,
        onCreated: onCreated,
        onUserGesture: onUserGesture,
        onMapTap: onMapTap,
        draggableMarkerId: draggableMarkerId,
        onMarkerDrag: onMarkerDrag,
      ),
    );
  }
}
