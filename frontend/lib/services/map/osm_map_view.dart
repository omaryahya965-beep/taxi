import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:latlong2/latlong.dart';

import '../../core/theme/design_tokens.dart';
import '../../core/utils/dev_log.dart';
import '../../models/route_config.dart';
import 'map_camera.dart';
import 'map_controller.dart';
import 'map_models.dart';
import 'marker_clusterer.dart';
import 'service_area_layer.dart';

/// Live street map via OpenStreetMap tiles.
///
/// Layers, bottom to top: OSM tiles (streets, labels, buildings), service area
/// (faint corridor), service route (subtle line), markers.
///
/// Rendering work is cached: route/area layers are rebuilt only when the
/// RouteConfig changes, and markers only when the marker set changes or the
/// zoom crosses a clustering step.
class OsmLiveMapView extends StatefulWidget {
  const OsmLiveMapView({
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

  /// Called when the user pans/zooms the map by hand.
  final VoidCallback? onUserGesture;

  /// Tapping empty map background (not a marker) -- used to place the
  /// passenger's pickup-selection marker at the tapped point. Null outside
  /// pickup selection, so normal map taps elsewhere are unaffected.
  final ValueChanged<MapLatLng>? onMapTap;

  /// The single marker (by id, from [markers]) that may be dragged, or null
  /// when nothing is draggable right now.
  final String? draggableMarkerId;

  /// Called continuously while [draggableMarkerId]'s marker is being dragged,
  /// with its new position.
  final ValueChanged<MapLatLng>? onMarkerDrag;

  @override
  State<OsmLiveMapView> createState() => _OsmLiveMapViewState();
}

/// Light blue coverage bubble: readable over map tiles at every zoom.
const Color _serviceAreaFill = Color(0x2238BDF8);
const Color _serviceAreaBorder = Color(0x730284C7);

/// The fixed service route, deliberately a different hue from the pickup
/// route so the two are never confused on the same map.
const Color _serviceRouteColor = Color(0xCC0F766E);

/// A strong-enough, neutral wash so the outside area unmistakably reads as
/// inactive territory, while remaining light enough that surrounding streets
/// stay faintly visible for geographic context.
const Color _outsideAreaMaskColor = Color(0xB2F5F7FA);

/// How far (degrees, ~110 km) the outside-area mask extends past the service
/// bounds. The camera is held near those bounds (containCenter) and the
/// widest viewport at min zoom spans well under 0.2 degrees, so this is
/// visually indistinguishable from "the whole world" while keeping every
/// coordinate small: a ±85 degree ring projects to ~1e8 px at zoom 19, which
/// costs precision and path tessellation for no visible benefit.
const double _maskMarginDegrees = 1.0;

/// Outer boundary of the outside-area mask (the service area is punched out
/// of it as a hole). Never touches tile data -- purely a drawn overlay, and
/// display-only: validation and eligibility never see it.
List<LatLng> _maskRing(RouteConfig? route, List<List<LatLng>> holes) {
  double south = 90, north = -90, west = 180, east = -180;
  final b = route?.bounds;
  if (b != null) {
    south = b.swLat;
    north = b.neLat;
    west = b.swLng;
    east = b.neLng;
  }
  for (final hole in holes) {
    for (final p in hole) {
      if (p.latitude < south) south = p.latitude;
      if (p.latitude > north) north = p.latitude;
      if (p.longitude < west) west = p.longitude;
      if (p.longitude > east) east = p.longitude;
    }
  }
  final s = (south - _maskMarginDegrees).clamp(-85.0, 85.0);
  final n = (north + _maskMarginDegrees).clamp(-85.0, 85.0);
  final w = (west - _maskMarginDegrees).clamp(-180.0, 180.0);
  final e = (east + _maskMarginDegrees).clamp(-180.0, 180.0);
  return [LatLng(s, w), LatLng(s, e), LatLng(n, e), LatLng(n, w)];
}

class _OsmLiveMapViewState extends State<OsmLiveMapView> with MapController {
  final fm.MapController _map = fm.MapController();

  /// Same box as the FlutterMap widget below, used to convert a drag
  /// gesture's global position into the local (widget-relative) offset that
  /// `MapCamera.screenOffsetToLatLng` expects.
  final GlobalKey _mapBoxKey = GlobalKey();
  void Function()? _onCameraIdleCallback;
  double _currentZoom = 15.0;
  Timer? _cameraIdleTimer;
  bool _mapReady = false;

  /// True once the service framing is part of the map's very first frame
  /// (`initialCameraFit`), so `onMapReady` must not move the camera again.
  late final bool _framedAtCreation = widget.routeConfig?.bounds != null;

  // Built once and never replaced, so the provider (and the one long-lived
  // HTTP client it owns, which keeps tile connections alive) survives every
  // rebuild; flutter_map disposes it with the TileLayer. Defaults are kept on
  // purpose: persistent on-disk caching (BuiltInMapCachingProvider, honours
  // HTTP cache headers) and abortObsoleteRequests (tiles left behind by a
  // fast pan/zoom stop downloading instead of queueing in front of the tiles
  // now on screen). See docs/MAPS_AND_GEO.md "Mobile performance".
  late final fm.TileProvider _tileProvider = fm.NetworkTileProvider();
  late final Widget _tileLayer = fm.TileLayer(
    // The official OSM standard layer over HTTPS: no {r} template, hence no
    // retina emulation (retinaMode false = one request per tile, not four),
    // and no fallbackUrl (it would only bypass the cache for a mirror).
    urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    userAgentPackageName: 'ps.servicemap.service_map',
    maxNativeZoom: 19,
    retinaMode: false,
    // One ring of neighbours around the viewport, no more: a wider buffer
    // queues requests for tiles nobody is looking at ahead of visible ones.
    panBuffer: 1,
    tileProvider: _tileProvider,
    tileDisplay: const fm.TileDisplay.instantaneous(),
  );

  // Static geometry layers, rebuilt only in `_refreshServiceLayers` (i.e. only
  // when RouteConfig actually changes) and reused as-is on every other
  // OsmLiveMapView.build() -- GPS ticks, realtime marker deltas, zoom-step
  // marker re-clustering. Passing the *same* widget instance back lets
  // Flutter's element diffing short-circuit entirely (`oldWidget == newWidget`
  // is trivially true for an identical object), which also protects
  // flutter_map's own per-layer projection/simplification cache: that cache
  // is cleared in `didUpdateWidget`, which only fires when the widget
  // instance is actually replaced. Without this, every unrelated rebuild
  // would silently force full re-simplification of the (potentially
  // hundred-plus-point) service-area/mask/route geometry, which is the
  // dominant cost behind pan/zoom jank on Android.
  RouteConfig? _routeSource;
  Widget? _serviceAreaLayer;
  Widget? _servicePolylineLayer;
  Widget? _officeMarkerLayer;

  List<MapMarkerData>? _markerSource;
  double? _markerZoomStep;
  List<fm.Marker> _builtMarkers = const [];

  // Per-marker widget cache, keyed by marker id. A single realtime delta (one
  // driver's GPS tick, one passenger's presence update) replaces the whole
  // `widget.markers` list, which by itself would force `_mapMarkers()` to
  // reconstruct every marker's widget -- and since flutter_map's MarkerLayer
  // matches children by `Marker.key` (our marker id) across rebuilds, a
  // *different* child instance for an unchanged marker is exactly what makes
  // Flutter repaint it (BoxShadow included) even though nothing about it
  // changed. Reusing the previous `fm.Marker` instance for any marker whose
  // `MapMarkerData` compares equal keeps that marker's element/render object
  // untouched, so only the marker(s) that actually moved get repainted. See
  // docs/MAPS_AND_GEO.md "Mobile performance".
  final Map<String, MapMarkerData> _markerDataCache = {};
  final Map<String, fm.Marker> _markerWidgetCache = {};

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
  double get _defaultZoom =>
      widget.routeConfig?.defaultZoom ?? MapCamera.localZoom;

  /// Keeps the camera center from wandering far outside the service-area
  /// bounds (the same padded bounds used to frame the initial view), so
  /// unrelated parts of the city are never more than a soft pan away rather
  /// than the default destination. Edges of the viewport may still show a
  /// little beyond the bounds at high zoom -- only the center is held.
  fm.CameraConstraint get _cameraConstraint {
    final b = widget.routeConfig?.bounds;
    if (b == null) return const fm.CameraConstraint.unconstrained();
    return fm.CameraConstraint.containCenter(
      bounds: fm.LatLngBounds(
        LatLng(b.swLat, b.swLng),
        LatLng(b.neLat, b.neLng),
      ),
    );
  }

  fm.CameraFit? get _initialCameraFit {
    final route = widget.routeConfig;
    final b = route?.bounds;
    if (b == null) return null;
    return fm.CameraFit.bounds(
      bounds: fm.LatLngBounds(
        LatLng(b.swLat, b.swLng),
        LatLng(b.neLat, b.neLng),
      ),
      padding: EdgeInsets.all(route!.mapPaddingPixels),
      maxZoom: _maxZoom,
    );
  }

  /// Clustering only depends on zoom when there are enough markers to cluster.
  double? get _zoomStep => MarkerClusterer.dependsOnZoom(widget.markers.length)
      ? (_currentZoom * 2).floorToDouble() / 2
      : null;

  @override
  void initState() {
    super.initState();
    _currentZoom = _defaultZoom;
    // Temporary startup timing diagnostics -- debug-only (devLog), safe to
    // leave in: they're one-shot per screen open, not per-frame. See
    // docs/MAPS_AND_GEO.md "Mobile startup".
    devLog(
      '[MAP-STARTUP] OsmLiveMapView.initState at ${DateTime.now().toIso8601String()}',
    );
  }

  @override
  void didUpdateWidget(OsmLiveMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The route config can arrive after the map is created (cache miss):
    // frame the service area once it is known. Never auto-follow GPS here.
    final route = widget.routeConfig;
    if (_mapReady &&
        route?.bounds != null &&
        (oldWidget.routeConfig?.bounds == null ||
            oldWidget.routeConfig!.version != route!.version)) {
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
  Future<void> recenter(MapLatLng target, {double zoom = 16}) =>
      moveTo(target, zoom: zoom);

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
  Future<void> fitPoints(
    List<MapLatLng> points, {
    double padding = 64.0,
  }) async {
    if (points.isEmpty) return;
    if (points.length == 1) return moveTo(points.first, zoom: _currentZoom);
    try {
      _map.fitCamera(
        fm.CameraFit.coordinates(
          coordinates: [
            for (final p in points) LatLng(p.latitude, p.longitude),
          ],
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

  /// Converts a drag gesture's screen-global position into a LatLng, or null
  /// if the map box isn't laid out yet (should not happen once visible).
  LatLng? _globalToLatLng(Offset global) {
    final box = _mapBoxKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached) return null;
    return _map.camera.screenOffsetToLatLng(box.globalToLocal(global));
  }

  @override
  Future<void> zoomBy(double delta) async {
    try {
      final cam = _map.camera;
      _map.move(cam.center, (cam.zoom + delta).clamp(_minZoom, _maxZoom));
    } catch (_) {}
  }

  /// Safety cap on point count for DISPLAY ONLY -- never touches the
  /// authoritative backend geometry, which is still used unchanged for
  /// eligibility/validation server-side (see docs/MAPS_AND_GEO.md). The real
  /// lines are far below the cap (route 78/334, area 131/160 points) and are
  /// drawn exactly as served: per-frame cost is dominated by the pixels a
  /// shape covers, not its vertex count, so decimating them bought nothing
  /// measurable and visibly cut corners (the old 120 cap halved the area
  /// outline). The cap only bounds an unexpectedly huge future geometry.
  static List<LatLng> _forDisplay(List<LatLng> points, {int maxPoints = 2000}) {
    if (points.length <= maxPoints) return points;
    final stride = (points.length / maxPoints).ceil();
    final reduced = [for (var i = 0; i < points.length; i += stride) points[i]];
    if (reduced.last != points.last) reduced.add(points.last);
    return reduced;
  }

  /// Service route and the light-blue service-area bubble beneath it.
  ///
  /// The area reads as coverage, not as a drawing: a low-opacity fill so OSM
  /// streets, labels and landmarks stay readable through it, with a slightly
  /// darker hairline edge so the zone still has a definite boundary. The route
  /// line is drawn in a separate, stronger colour on the layer above, so it
  /// never dissolves into the area it sits in.
  ///
  /// Builds and caches the actual layer *widgets* (not just their point
  /// lists), and only when [RouteConfig] identity actually changes -- see the
  /// field-level comment above for why that matters on Android.
  void _refreshServiceLayers() {
    final route = widget.routeConfig;
    if (identical(route, _routeSource)) return;
    _routeSource = route;
    // Authoritative geometry from the backend; no fallback shapes. One polygon
    // per shape: when the covered streets aren't all connected to the primary
    // route, the backend can legitimately return several disjoint outlines,
    // rendered as separate faint patches rather than joined by a stray line.
    final shapes = <List<LatLng>>[
      for (final shape in route?.serviceAreaShapes ?? const [])
        if (shape.length >= 3)
          _forDisplay([for (final p in shape) LatLng(p.latitude, p.longitude)]),
    ];
    // Everything outside the service area reads as inactive territory: an
    // outer ring well past the bounds with the service-area shape(s) cut out
    // as holes, so only the area outside the blue bubble is tinted -- the
    // tiles inside the hole are untouched, never cropped or re-rendered.
    // Mask, bubble and its border are one ServiceAreaLayer: its fills skip
    // anti-aliasing, which was the dominant per-frame cost on Flutter Web
    // (see ServiceAreaLayer and docs/MAPS_AND_GEO.md "Web rendering").
    _serviceAreaLayer = shapes.isEmpty
        ? null
        : ServiceAreaLayer(
            shapes: shapes,
            maskRing: _maskRing(route, shapes),
            maskColor: _outsideAreaMaskColor,
            fillColor: _serviceAreaFill,
            borderColor: _serviceAreaBorder,
            borderWidth: 1.4,
          );

    final routePoints = route?.polylinePoints ?? const [];
    _servicePolylineLayer = routePoints.length < 2
        ? null
        : fm.PolylineLayer(
            polylines: [
              fm.Polyline(
                points: _forDisplay([
                  for (final p in routePoints) LatLng(p.latitude, p.longitude),
                ]),
                strokeWidth: 5.0,
                color: _serviceRouteColor,
                borderStrokeWidth: 1.5,
                borderColor: Colors.white.withValues(alpha: 0.85),
              ),
            ],
          );

    // Reference anchor (e.g. dispatch office): a static landmark, never an
    // operational marker, shown identically to both apps.
    final office = route?.officePoint;
    _officeMarkerLayer = office == null
        ? null
        : fm.MarkerLayer(
            markers: [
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
                      border: Border.all(
                        color: const Color(0xFF0F766E),
                        width: 2,
                      ),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x33000000),
                          blurRadius: 4,
                          offset: Offset(0, 1),
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.storefront_rounded,
                      size: 14,
                      color: Color(0xFF0F766E),
                    ),
                  ),
                ),
              ),
            ],
          );
  }

  List<fm.Marker> _mapMarkers() {
    final step = _zoomStep;
    if (_markerSource == widget.markers && _markerZoomStep == step) {
      return _builtMarkers;
    }
    _markerSource = widget.markers;
    _markerZoomStep = step;
    final seenIds = <String>{};
    final built = [
      for (final item in MarkerClusterer.cluster(
        markers: widget.markers,
        zoom: _currentZoom,
      ))
        switch (item) {
          SingleMarkerItem(:final marker) => _singleMarker(marker, seenIds),
          ClusterMarkerItem(:final cluster) => _clusterMarker(cluster),
        },
    ];
    // Drop cache entries for markers no longer present (ended shift,
    // cancelled presence) so the cache doesn't grow unbounded.
    _markerDataCache.removeWhere((id, _) => !seenIds.contains(id));
    _markerWidgetCache.removeWhere((id, _) => !seenIds.contains(id));
    return _builtMarkers = built;
  }

  fm.Marker _singleMarker(MapMarkerData marker, Set<String> seenIds) {
    seenIds.add(marker.id);
    final isDraggable =
        widget.onMarkerDrag != null && marker.id == widget.draggableMarkerId;
    // The draggable marker's position changes on (almost) every frame of a
    // drag, so it naturally misses the cache below (position is part of
    // MapMarkerData equality) and gets a fresh gesture handler each time --
    // no separate cache bypass needed.
    final cachedWidget = _markerWidgetCache[marker.id];
    if (!isDraggable &&
        cachedWidget != null &&
        _markerDataCache[marker.id] == marker) {
      return cachedWidget;
    }
    final size = marker.kind == MapMarkerKind.user
        ? 32.0
        : (marker.kind == MapMarkerKind.pickupSelection ? 70.0 : 58.0);
    final icon = Center(child: MapMarkerIcon(marker: marker));
    // Long-press-then-drag, not a plain touch-drag: the marker sits inside
    // the same gesture region flutter_map uses for panning the map, so a
    // bare pan gesture on it would compete with (and often lose to) the
    // map's own pan recognizer in the same gesture arena. A long press
    // reliably wins that arena instead -- the map's pan/scale recognizers
    // reject once the press has held still past the pan slop's time window,
    // *before* any movement is reported -- and it also protects against an
    // accidental nudge while the passenger is just panning the map near the
    // marker. See AppStrings.choosePickupHint for the matching on-screen copy.
    final child = isDraggable
        ? GestureDetector(
            behavior: HitTestBehavior.opaque,
            onLongPressMoveUpdate: (details) {
              final ll = _globalToLatLng(details.globalPosition);
              if (ll != null) {
                widget.onMarkerDrag!(MapLatLng(ll.latitude, ll.longitude));
              }
            },
            child: icon,
          )
        : GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => widget.onMarkerTap?.call(marker),
            child: icon,
          );
    final built = fm.Marker(
      key: ValueKey(marker.id),
      point: LatLng(marker.position.latitude, marker.position.longitude),
      width: size,
      height: size,
      child: child,
    );
    _markerDataCache[marker.id] = marker;
    _markerWidgetCache[marker.id] = built;
    return built;
  }

  fm.Marker _clusterMarker(MapMarkerCluster cluster) {
    return fm.Marker(
      key: ValueKey(cluster.id),
      point: LatLng(cluster.position.latitude, cluster.position.longitude),
      width: 46.0,
      height: 46.0,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => moveTo(
          cluster.position,
          zoom: (_currentZoom + 2.5).clamp(_minZoom, _maxZoom),
        ),
        child: Container(
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [
                AppDesignTokens.primaryTealDark,
                AppDesignTokens.primaryTeal,
              ],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            shape: BoxShape.circle,
            boxShadow: const [
              BoxShadow(
                color: Color(0x400F766E),
                blurRadius: 8,
                offset: Offset(0, 3),
              ),
            ],
            border: Border.all(color: Colors.white, width: 2.5),
          ),
          child: Center(
            child: Text(
              '${cluster.count}',
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                fontSize: 15,
              ),
            ),
          ),
        ),
      ),
    );
  }

  // MapOptions compares its callbacks and initialCameraFit by identity, so a
  // fresh MapOptions per build (new closures, new CameraFit) always looked
  // "changed" and pushed a new state through FlutterMap's controller on every
  // GPS tick or realtime delta. Built once per route / tap mode instead, with
  // method tear-offs (equal across builds) for the callbacks.
  fm.MapOptions? _options;
  RouteConfig? _optionsRoute;
  bool? _optionsHasTap;

  fm.MapOptions get _mapOptions {
    final hasTap = widget.onMapTap != null;
    if (_options != null &&
        identical(_optionsRoute, widget.routeConfig) &&
        _optionsHasTap == hasTap) {
      return _options!;
    }
    _optionsRoute = widget.routeConfig;
    _optionsHasTap = hasTap;
    return _options = fm.MapOptions(
      // Bounds known at creation: the first frame is already framed on the
      // service area -- no centre/zoom guess followed by a second camera move
      // once the map reports ready.
      initialCenter: _initialCenter,
      initialZoom: _defaultZoom,
      initialCameraFit: _initialCameraFit,
      minZoom: _minZoom,
      maxZoom: _maxZoom,
      backgroundColor: const Color(0xFFE8EEF4),
      cameraConstraint: _cameraConstraint,
      onPositionChanged: _onPositionChanged,
      onTap: hasTap ? _handleMapTap : null,
      onMapReady: _handleMapReady,
    );
  }

  void _handleMapTap(fm.TapPosition _, LatLng point) =>
      widget.onMapTap?.call(MapLatLng(point.latitude, point.longitude));

  void _handleMapReady() {
    devLog(
      '[MAP-STARTUP] onMapReady (map interactive, first tiles requested) at ${DateTime.now().toIso8601String()}',
    );
    _mapReady = true;
    widget.onCreated?.call(this);
    final route = widget.routeConfig;
    if (!_framedAtCreation && route?.bounds != null) {
      _fitRoute(route!);
    }
  }

  // The FlutterMap subtree is reused as-is unless its options or marker list
  // actually changed, so a rebuild that changes nothing on the map (e.g. a
  // callback-only change from the dashboard) does no map work at all.
  Widget? _mapWidget;
  fm.MapOptions? _mapWidgetOptions;
  List<fm.Marker>? _mapWidgetMarkers;

  @override
  Widget build(BuildContext context) {
    _refreshServiceLayers();
    final options = _mapOptions;
    final markers = _mapMarkers();
    if (_mapWidget == null ||
        !identical(options, _mapWidgetOptions) ||
        !identical(markers, _mapWidgetMarkers)) {
      _mapWidgetOptions = options;
      _mapWidgetMarkers = markers;
      _mapWidget = fm.FlutterMap(
        mapController: _map,
        options: options,
        children: [
          _tileLayer,
          // Directly above the tiles: fades everything outside the service
          // area without touching a single tile pixel, then the bubble and its
          // border. Same cached widget instances across rebuilds unless the
          // route actually changed -- see `_refreshServiceLayers`.
          ?_serviceAreaLayer,
          ?_servicePolylineLayer,
          ?_officeMarkerLayer,
          fm.MarkerLayer(markers: markers),
          const fm.SimpleAttributionWidget(source: Text('OpenStreetMap')),
        ],
      );
    }

    return Directionality(
      textDirection: TextDirection.ltr,
      child: RepaintBoundary(
        child: ColoredBox(
          color: const Color(0xFFE8EEF4),
          child: SizedBox.expand(key: _mapBoxKey, child: _mapWidget),
        ),
      ),
    );
  }
}

class MapMarkerIcon extends StatelessWidget {
  const MapMarkerIcon({super.key, required this.marker});

  final MapMarkerData marker;

  /// One small pill under the marker for the "أنا جاي" state; only badged
  /// markers pay for it, and the marker cache means only they rebuild.
  static Widget _withBadge(Widget circle, MarkerBadge badge) {
    final (text, color) = switch (badge) {
      MarkerBadge.coming => ('جايك', AppDesignTokens.acknowledged),
      MarkerBadge.mine => ('متجه إليه', AppDesignTokens.acknowledged),
      MarkerBadge.claimed => ('سائق متجه', AppDesignTokens.textSecondary),
    };
    return Stack(
      alignment: Alignment.center,
      clipBehavior: Clip.none,
      children: [
        Container(
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: color, width: 3),
          ),
        ),
        circle,
        Positioned(
          bottom: -6,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w800,
                color: Colors.white,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Color get _background {
    switch (marker.kind) {
      case MapMarkerKind.user:
      case MapMarkerKind.driverSelf:
      // Fixed blue bus for every driver, regardless of seat status -- the
      // colour is not a status indicator (seat count is still shown via the
      // white pill badge on the marker itself).
      case MapMarkerKind.driver:
        return const Color(0xFF2563EB);
      case MapMarkerKind.passengerWaiting:
      case MapMarkerKind.passenger:
        return AppDesignTokens.waiting;
      case MapMarkerKind.pickupSelection:
        return AppDesignTokens.waiting;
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
          boxShadow: const [
            BoxShadow(
              color: Color(0x662563EB),
              blurRadius: 10,
              spreadRadius: 2,
            ),
          ],
        ),
        // Always the bus icon -- it must never swap to a direction arrow once
        // the driver starts moving and a heading becomes available.
        child: const Center(
          child: Icon(
            Icons.directions_bus_rounded,
            size: 20,
            color: Colors.white,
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
          boxShadow: const [
            BoxShadow(
              color: Color(0x662563EB),
              blurRadius: 10,
              spreadRadius: 2,
            ),
          ],
        ),
        child: const Center(
          child: Icon(Icons.my_location_rounded, size: 14, color: Colors.white),
        ),
      );
    }

    if (marker.kind == MapMarkerKind.pickupSelection) {
      // The largest marker on the map, in the same amber/"waiting-passenger"
      // colour and person icon as everywhere else the app shows a waiting
      // rider -- with a loose outer halo hinting it can be dragged, so it
      // never mistaken for the GPS dot or a driver.
      return Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color.withValues(alpha: 0.16),
            ),
          ),
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 3),
              boxShadow: [
                BoxShadow(
                  color: color.withValues(alpha: 0.35),
                  blurRadius: 10,
                  spreadRadius: 1,
                ),
              ],
            ),
            child: const Icon(
              Icons.hail_rounded,
              size: 24,
              color: Colors.white,
            ),
          ),
        ],
      );
    }

    final icon = marker.kind == MapMarkerKind.driver
        ? Icons.directions_bus_rounded
        : Icons.hail_rounded;

    final circle = Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2.5),
        boxShadow: const [
          BoxShadow(
            color: Color(0x33000000),
            blurRadius: 6,
            offset: Offset(0, 3),
          ),
        ],
      ),
      child: Icon(icon, size: 22, color: Colors.white),
    );

    final badge = marker.badge;
    if (marker.kind != MapMarkerKind.driver) {
      if (badge == null) return circle;
      return _withBadge(circle, badge);
    }
    final seats = marker.subtitle;
    final driverCircle = badge == MarkerBadge.coming
        ? _withBadge(circle, badge!)
        : circle;
    return Stack(
      alignment: Alignment.center,
      clipBehavior: Clip.none,
      children: [
        driverCircle,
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
                child: Icon(
                  Icons.arrow_drop_up_rounded,
                  size: 20,
                  color: Color(0xFF1E293B),
                ),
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
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black26,
                    blurRadius: 3,
                    offset: Offset(0, 1),
                  ),
                ],
              ),
              child: Text(
                seats,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w900,
                  color: color,
                ),
              ),
            ),
          ),
      ],
    );
  }
}
