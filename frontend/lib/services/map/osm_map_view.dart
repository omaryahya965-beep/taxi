import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:latlong2/latlong.dart';

import '../../core/theme/design_tokens.dart';
import '../../models/route_config.dart';
import 'map_camera.dart';
import 'map_controller.dart';
import 'map_models.dart';
import 'marker_clusterer.dart';

/// Live street map via OpenStreetMap tiles.
///
/// Layers, bottom to top: OSM tiles (streets, labels, buildings), service area
/// (faint corridor), service route (subtle line), operational lines (pickup
/// route, strong), markers.
///
/// Rendering work is cached: route/area layers are rebuilt only when the
/// RouteConfig changes, operational lines only when their point lists change,
/// and markers only when the marker set changes or the zoom crosses a
/// clustering step.
class OsmLiveMapView extends StatefulWidget {
  const OsmLiveMapView({
    super.key,
    required this.markers,
    this.routeConfig,
    this.userLocation,
    this.onMarkerTap,
    this.onCreated,
    this.lines = const [],
    this.onUserGesture,
  });

  final List<MapMarkerData> markers;
  final RouteConfig? routeConfig;
  final MapLatLng? userLocation;
  final ValueChanged<MapMarkerData>? onMarkerTap;
  final ValueChanged<MapController>? onCreated;

  /// Operational overlays (pickup route). The service route and service area
  /// come from [routeConfig] and are never mixed with these.
  final List<MapLine> lines;

  /// Called when the user pans/zooms the map by hand.
  final VoidCallback? onUserGesture;

  @override
  State<OsmLiveMapView> createState() => _OsmLiveMapViewState();
}

class _OsmLiveMapViewState extends State<OsmLiveMapView> with MapController {
  final fm.MapController _map = fm.MapController();
  void Function()? _onCameraIdleCallback;
  double _currentZoom = 15.0;
  Timer? _cameraIdleTimer;
  bool _mapReady = false;

  RouteConfig? _routeSource;
  List<fm.Polyline> _servicePolylines = const [];
  List<fm.Polygon> _areaPolygons = const [];
  List<fm.Marker> _officeMarkers = const [];
  final Map<String, (List<MapLatLng>, MapLineStyle, fm.Polyline)> _lineCache = {};

  List<MapMarkerData>? _markerSource;
  double? _markerZoomStep;
  List<fm.Marker> _builtMarkers = const [];

  LatLng get _initialCenter {
    final c = widget.routeConfig?.center;
    if (c != null) return LatLng(c.latitude, c.longitude);
    final user = widget.userLocation;
    if (user != null) return LatLng(user.latitude, user.longitude);
    // No service geometry and no GPS yet: neutral until data arrives.
    return const LatLng(0, 0);
  }

  double get _minZoom => widget.routeConfig?.minZoom ?? MapCamera.minZoom;
  double get _maxZoom => widget.routeConfig?.maxZoom ?? MapCamera.maxZoom;
  double get _defaultZoom => widget.routeConfig?.defaultZoom ?? MapCamera.localZoom;

  /// Clustering only depends on zoom when there are enough markers to cluster.
  double? get _zoomStep => MarkerClusterer.dependsOnZoom(widget.markers.length)
      ? (_currentZoom * 2).floorToDouble() / 2
      : null;

  @override
  void initState() {
    super.initState();
    _currentZoom = _defaultZoom;
  }

  @override
  void didUpdateWidget(OsmLiveMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The route config can arrive after the map is created (cache miss):
    // frame the service area once it is known. Never auto-follow GPS here.
    final route = widget.routeConfig;
    if (_mapReady &&
        route?.bounds != null &&
        (oldWidget.routeConfig?.bounds == null || oldWidget.routeConfig!.version != route!.version)) {
      _fitRoute(route!);
    }
  }

  @override
  void dispose() {
    _cameraIdleTimer?.cancel();
    _map.dispose();
    super.dispose();
  }

  void _onPositionChanged(fm.MapCamera camera, bool hasGesture) {
    if (hasGesture) widget.onUserGesture?.call();
    final previousStep = _zoomStep;
    _currentZoom = camera.zoom;
    if (_zoomStep != previousStep) setState(() {});

    final idle = _onCameraIdleCallback;
    if (idle != null) {
      _cameraIdleTimer?.cancel();
      _cameraIdleTimer = Timer(const Duration(milliseconds: 350), idle);
    }
  }

  @override
  void onCameraIdle(void Function() callback) {
    _onCameraIdleCallback = callback;
  }

  void _fitRoute(RouteConfig route) {
    final b = route.bounds!;
    fitBounds(
      MapLatLng(b.swLat, b.swLng),
      MapLatLng(b.neLat, b.neLng),
      padding: route.mapPaddingPixels,
    );
  }

  @override
  Future<void> moveTo(MapLatLng target, {double zoom = 16}) async {
    try {
      _map.move(LatLng(target.latitude, target.longitude), zoom);
    } catch (_) {}
  }

  @override
  Future<void> recenter(MapLatLng target, {double zoom = 16}) => moveTo(target, zoom: zoom);

  @override
  Future<void> fitBounds(
    MapLatLng southWest,
    MapLatLng northEast, {
    double padding = 32.0,
  }) async {
    try {
      _map.fitCamera(
        fm.CameraFit.bounds(
          bounds: fm.LatLngBounds(
            LatLng(southWest.latitude, southWest.longitude),
            LatLng(northEast.latitude, northEast.longitude),
          ),
          padding: EdgeInsets.all(padding),
          maxZoom: _maxZoom,
        ),
      );
    } catch (_) {
      await moveTo(
        MapLatLng(
          (southWest.latitude + northEast.latitude) / 2,
          (southWest.longitude + northEast.longitude) / 2,
        ),
      );
    }
  }

  @override
  Future<void> fitPoints(List<MapLatLng> points, {double padding = 64.0}) async {
    if (points.isEmpty) return;
    if (points.length == 1) return moveTo(points.first, zoom: _currentZoom);
    try {
      _map.fitCamera(
        fm.CameraFit.coordinates(
          coordinates: [for (final p in points) LatLng(p.latitude, p.longitude)],
          padding: EdgeInsets.all(padding),
          maxZoom: _maxZoom,
          minZoom: _minZoom,
        ),
      );
    } catch (_) {}
  }

  @override
  Future<void> follow(MapLatLng target) async {
    try {
      _map.move(LatLng(target.latitude, target.longitude), _map.camera.zoom);
    } catch (_) {}
  }

  @override
  Future<void> zoomBy(double delta) async {
    try {
      final cam = _map.camera;
      _map.move(cam.center, (cam.zoom + delta).clamp(_minZoom, _maxZoom));
    } catch (_) {}
  }

  /// Service route (subtle, persistent) and service area (faint corridor).
  void _refreshServiceLayers() {
    final route = widget.routeConfig;
    if (identical(route, _routeSource)) return;
    _routeSource = route;
    // Authoritative geometry from the backend; no fallback shapes. One polygon
    // per shape: when the covered streets aren't all connected to the primary
    // route, the backend can legitimately return several disjoint outlines,
    // rendered as separate faint patches rather than joined by a stray line.
    _areaPolygons = route == null
        ? const []
        : [
            for (final shape in route.serviceAreaShapes)
              if (shape.length >= 3)
                fm.Polygon(
                  points: [for (final p in shape) LatLng(p.latitude, p.longitude)],
                  color: const Color(0xFF0F766E).withValues(alpha: 0.06),
                  borderColor: const Color(0xFF0F766E).withValues(alpha: 0.25),
                  borderStrokeWidth: 1.0,
                ),
          ];
    _servicePolylines = route == null || route.polylinePoints.length < 2
        ? const []
        : [
            fm.Polyline(
              points: [for (final p in route.polylinePoints) LatLng(p.latitude, p.longitude)],
              strokeWidth: 4.0,
              color: const Color(0xFF0F766E).withValues(alpha: 0.55),
            ),
          ];
    // Reference anchor (e.g. dispatch office): a static landmark, never an
    // operational marker, shown identically to both apps.
    final office = route?.officePoint;
    _officeMarkers = office == null
        ? const []
        : [
            fm.Marker(
              key: const ValueKey('office-landmark'),
              point: LatLng(office.latitude, office.longitude),
              width: 26,
              height: 26,
              child: IgnorePointer(
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                    border: Border.all(color: const Color(0xFF0F766E), width: 2),
                    boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 4, offset: Offset(0, 1))],
                  ),
                  child: const Icon(Icons.storefront_rounded, size: 14, color: Color(0xFF0F766E)),
                ),
              ),
            ),
          ];
  }

  List<fm.Polyline> _operationalLines() {
    final result = <fm.Polyline>[];
    final seen = <String>{};
    for (final line in widget.lines) {
      if (line.points.length < 2) continue;
      seen.add(line.id);
      final cached = _lineCache[line.id];
      if (cached != null && identical(cached.$1, line.points) && cached.$2 == line.style) {
        result.add(cached.$3);
        continue;
      }
      final polyline = styledPolyline(line);
      _lineCache[line.id] = (line.points, line.style, polyline);
      result.add(polyline);
    }
    _lineCache.removeWhere((id, _) => !seen.contains(id));
    return result;
  }

  List<fm.Marker> _mapMarkers() {
    final step = _zoomStep;
    if (_markerSource == widget.markers && _markerZoomStep == step) {
      return _builtMarkers;
    }
    _markerSource = widget.markers;
    _markerZoomStep = step;
    return _builtMarkers = [
      for (final item in MarkerClusterer.cluster(markers: widget.markers, zoom: _currentZoom))
        switch (item) {
          SingleMarkerItem(:final marker) => _singleMarker(marker),
          ClusterMarkerItem(:final cluster) => _clusterMarker(cluster),
        },
    ];
  }

  fm.Marker _singleMarker(MapMarkerData marker) {
    final size = marker.kind == MapMarkerKind.user ? 32.0 : 58.0;
    return fm.Marker(
      key: ValueKey(marker.id),
      point: LatLng(marker.position.latitude, marker.position.longitude),
      width: size,
      height: size,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => widget.onMarkerTap?.call(marker),
        child: Center(child: MapMarkerIcon(marker: marker)),
      ),
    );
  }

  fm.Marker _clusterMarker(MapMarkerCluster cluster) {
    return fm.Marker(
      key: ValueKey(cluster.id),
      point: LatLng(cluster.position.latitude, cluster.position.longitude),
      width: 46.0,
      height: 46.0,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => moveTo(cluster.position, zoom: (_currentZoom + 2.5).clamp(_minZoom, _maxZoom)),
        child: Container(
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [AppDesignTokens.primaryTealDark, AppDesignTokens.primaryTeal],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            shape: BoxShape.circle,
            boxShadow: const [
              BoxShadow(color: Color(0x400F766E), blurRadius: 8, offset: Offset(0, 3)),
            ],
            border: Border.all(color: Colors.white, width: 2.5),
          ),
          child: Center(
            child: Text(
              '${cluster.count}',
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _refreshServiceLayers();
    final lines = _operationalLines();

    return Directionality(
      textDirection: TextDirection.ltr,
      child: RepaintBoundary(
        child: ColoredBox(
          color: const Color(0xFFE8EEF4),
          child: SizedBox.expand(
            child: fm.FlutterMap(
              mapController: _map,
              options: fm.MapOptions(
                initialCenter: _initialCenter,
                initialZoom: _defaultZoom,
                minZoom: _minZoom,
                maxZoom: _maxZoom,
                backgroundColor: const Color(0xFFE8EEF4),
                onPositionChanged: _onPositionChanged,
                onMapReady: () {
                  _mapReady = true;
                  widget.onCreated?.call(this);
                  final route = widget.routeConfig;
                  if (route?.bounds != null) _fitRoute(route!);
                },
              ),
              children: [
                fm.TileLayer(
                  urlTemplate: 'https://tile.openstreetmap.de/{z}/{x}/{y}.png',
                  fallbackUrl: 'https://a.tile.openstreetmap.fr/osmfr/{z}/{x}/{y}.png',
                  userAgentPackageName: 'ps.servicemap.service_map',
                  maxNativeZoom: 19,
                  panBuffer: 2,
                  keepBuffer: 4,
                  tileProvider: fm.NetworkTileProvider(abortObsoleteRequests: false),
                  tileDisplay: const fm.TileDisplay.instantaneous(),
                ),
                if (_areaPolygons.isNotEmpty) fm.PolygonLayer(polygons: _areaPolygons),
                if (_servicePolylines.isNotEmpty) fm.PolylineLayer(polylines: _servicePolylines),
                if (lines.isNotEmpty) fm.PolylineLayer(polylines: lines),
                if (_officeMarkers.isNotEmpty) fm.MarkerLayer(markers: _officeMarkers),
                fm.MarkerLayer(markers: _mapMarkers()),
                const fm.SimpleAttributionWidget(source: Text('OpenStreetMap')),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Visual hierarchy of line overlays: the pickup route is always stronger than
/// the service route.
fm.Polyline styledPolyline(MapLine line) {
  final points = [for (final p in line.points) LatLng(p.latitude, p.longitude)];
  switch (line.style) {
    case MapLineStyle.pickupNavigation:
      return fm.Polyline(
        points: points,
        strokeWidth: 7.0,
        color: const Color(0xFF2563EB),
        borderStrokeWidth: 2.5,
        borderColor: Colors.white,
      );
    case MapLineStyle.pickupPreview:
      return fm.Polyline(
        points: points,
        strokeWidth: 4.0,
        color: const Color(0xFF2563EB).withValues(alpha: 0.45),
      );
    case MapLineStyle.pickupFallback:
      return fm.Polyline(
        points: points,
        strokeWidth: 3.0,
        color: const Color(0xFF2563EB).withValues(alpha: 0.6),
        pattern: fm.StrokePattern.dashed(segments: const [10, 8]),
      );
    case MapLineStyle.serviceRoute:
      return fm.Polyline(
        points: points,
        strokeWidth: 4.0,
        color: const Color(0xFF0F766E).withValues(alpha: 0.55),
      );
  }
}

class MapMarkerIcon extends StatelessWidget {
  const MapMarkerIcon({super.key, required this.marker});

  final MapMarkerData marker;

  Color get _background {
    switch (marker.kind) {
      case MapMarkerKind.user:
      case MapMarkerKind.driverSelf:
        return const Color(0xFF2563EB);
      case MapMarkerKind.passengerWaiting:
      case MapMarkerKind.passenger:
        return AppDesignTokens.waiting;
      case MapMarkerKind.passengerAcknowledged:
        return marker.acknowledgedByMe ? AppDesignTokens.acknowledged : AppDesignTokens.offline;
      case MapMarkerKind.passengerPickedUp:
        return AppDesignTokens.pickedUp;
      case MapMarkerKind.driver:
        switch (marker.status) {
          case 'available':
            return AppDesignTokens.primaryTeal;
          case 'almost_full':
            return AppDesignTokens.waiting;
          case 'full':
            return AppDesignTokens.error;
          default:
            return AppDesignTokens.offline;
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final color = _background;
    final heading = marker.heading;

    if (marker.kind == MapMarkerKind.driverSelf) {
      return Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 3),
          boxShadow: const [BoxShadow(color: Color(0x662563EB), blurRadius: 10, spreadRadius: 2)],
        ),
        child: Center(
          child: heading == null
              ? const Icon(Icons.directions_bus_rounded, size: 20, color: Colors.white)
              : Transform.rotate(
                  key: const ValueKey('heading-arrow'),
                  angle: heading * math.pi / 180,
                  child: const Icon(Icons.navigation_rounded, size: 22, color: Colors.white),
                ),
        ),
      );
    }

    if (marker.kind == MapMarkerKind.user) {
      return Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 3),
          boxShadow: const [BoxShadow(color: Color(0x662563EB), blurRadius: 10, spreadRadius: 2)],
        ),
        child: const Center(child: Icon(Icons.my_location_rounded, size: 14, color: Colors.white)),
      );
    }

    final IconData icon;
    if (marker.kind == MapMarkerKind.driver) {
      icon = Icons.directions_bus_rounded;
    } else if (marker.kind == MapMarkerKind.passengerPickedUp) {
      icon = Icons.check_rounded;
    } else if (marker.kind == MapMarkerKind.passengerAcknowledged) {
      icon = marker.acknowledgedByMe ? Icons.check_circle_rounded : Icons.lock_clock;
    } else {
      icon = Icons.hail_rounded;
    }

    final circle = Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(
          color: marker.highlighted ? const Color(0xFF2563EB) : Colors.white,
          width: marker.highlighted ? 3.5 : 2.5,
        ),
        boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 6, offset: Offset(0, 3))],
      ),
      child: Icon(icon, size: 22, color: Colors.white),
    );

    if (marker.kind != MapMarkerKind.driver) return circle;
    final seats = marker.subtitle;
    return Stack(
      alignment: Alignment.center,
      clipBehavior: Clip.none,
      children: [
        circle,
        if (heading != null)
          // Direction-of-travel chevron around the vehicle marker.
          Transform.rotate(
            key: const ValueKey('heading-arrow'),
            angle: heading * math.pi / 180,
            child: const SizedBox(
              width: 58,
              height: 58,
              child: Align(
                alignment: Alignment.topCenter,
                child: Icon(Icons.arrow_drop_up_rounded, size: 20, color: Color(0xFF1E293B)),
              ),
            ),
          ),
        if (seats != null && seats.isNotEmpty)
          Positioned(
            top: 2,
            right: 2,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: color, width: 1.5),
                boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 3, offset: Offset(0, 1))],
              ),
              child: Text(
                seats,
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w900, color: color),
              ),
            ),
          ),
      ],
    );
  }
}
