import '../core/utils/validators.dart';
import 'lat_lng_point.dart';

class RouteBounds {
  const RouteBounds({
    required this.swLat,
    required this.swLng,
    required this.neLat,
    required this.neLng,
  });

  final double swLat;
  final double swLng;
  final double neLat;
  final double neLng;

  factory RouteBounds.fromJson(Map<String, dynamic> json) {
    return RouteBounds(
      swLat: (json['sw_lat'] as num).toDouble(),
      swLng: (json['sw_lng'] as num).toDouble(),
      neLat: (json['ne_lat'] as num).toDouble(),
      neLng: (json['ne_lng'] as num).toDouble(),
    );
  }

  Map<String, dynamic> toJson() => {
        'sw_lat': swLat,
        'sw_lng': swLng,
        'ne_lat': neLat,
        'ne_lng': neLng,
      };

  LatLngPoint get center => LatLngPoint((swLat + neLat) / 2.0, (swLng + neLng) / 2.0);

  bool contains(double lat, double lng) =>
      lat >= swLat && lat <= neLat && lng >= swLng && lng <= neLng;
}

/// Map configuration of one service, shared identically by the passenger and
/// driver apps. Two independent input geometries feed it on the backend
/// (never confused with each other):
///
/// * [polylinePoints]    PRIMARY route centerline (single driving line,
///                       `Service.route_geom`)
/// * [serviceAreaShapes] the broader network of covered streets around it
///                       (`Service.service_area_geom`, optional), already
///                       buffered into one or more polygon outlines by the
///                       backend -- more than one shape means the covered
///                       streets are not all connected to the primary route.
/// * [bounds]            camera focus: service area + `map_padding_m`
/// * [officePoint]       reference anchor (e.g. dispatch office), shown as a
///                       landmark; never affects bounds or validation.
///
/// Every value comes from the backend; nothing geographic is hardcoded here,
/// so refining the real route/service area later needs no Flutter changes.
class RouteConfig {
  const RouteConfig({
    required this.id,
    required this.name,
    required this.nameAr,
    required this.fromArea,
    required this.fromAreaAr,
    required this.toArea,
    required this.toAreaAr,
    this.isActive = true,
    this.corridorWidthM = 1500,
    this.corridorValidationEnabled = false,
    this.serviceAreaWidthM = 300,
    this.mapPaddingM = 150,
    this.requestTtlMin = 20,
    this.ackTtlMin = 15,
    this.defaultZoom = 15.0,
    this.minZoom = 13.0,
    this.maxZoom = 19.0,
    this.mapPaddingPixels = 24.0,
    this.version = 1,
    this.routeVerified = false,
    this.bounds,
    this.polylinePoints = const [],
    this.serviceAreaShapes = const [],
    this.configuredCenter,
    this.officePoint,
  });

  /// Beyond this distance from the service focus a GPS fix is treated as
  /// "not here" for camera purposes (e.g. testing from another city).
  static const farFromServiceMeters = 25000.0;

  final String id;
  final String name;
  final String nameAr;
  final String fromArea;
  final String fromAreaAr;
  final String toArea;
  final String toAreaAr;
  final bool isActive;
  final int corridorWidthM;
  final bool corridorValidationEnabled;
  final int serviceAreaWidthM;
  final int mapPaddingM;
  final int requestTtlMin;
  final int ackTtlMin;
  final double defaultZoom;
  final double minZoom;
  final double maxZoom;
  final double mapPaddingPixels;
  final int version;
  final bool routeVerified;
  final RouteBounds? bounds;
  final List<LatLngPoint> polylinePoints;

  /// One entry per covered-area polygon outline. Almost always a single
  /// shape; more than one means the traced streets are not all connected to
  /// route_geom, which the map renders as separate faint patches rather than
  /// joining them with a spurious line.
  final List<List<LatLngPoint>> serviceAreaShapes;
  final LatLngPoint? configuredCenter;
  final LatLngPoint? officePoint;

  /// Labels always come from the Service record, never from any per-line
  /// special case here: a new line is named entirely from backend data.
  String get displayNameAr => nameAr.isNotEmpty ? nameAr : name;

  String get displayToAreaAr => toAreaAr.isNotEmpty ? toAreaAr : toArea;

  /// Camera focus point, or null when the service has no geometry at all.
  LatLngPoint? get center => configuredCenter ?? bounds?.center;

  /// Whether [lat]/[lng] falls inside the service-area polygon exactly as the
  /// backend generated it (`serviceAreaShapes` -- the same persisted artifact
  /// `services.geometry.covers_point` validates against server-side; see
  /// AGENTS.md "one geometry source of truth"). Used only to give the
  /// passenger immediate feedback while choosing a pickup point on the map --
  /// the server independently re-validates the confirmed point and remains
  /// the final authority regardless of what this returns.
  ///
  /// When the service has no area geometry at all, every point is treated as
  /// allowed, mirroring `covers_point`'s "True when no area is defined".
  bool containsPoint(double lat, double lng) {
    if (serviceAreaShapes.isEmpty) return true;
    for (final ring in serviceAreaShapes) {
      if (_ringContainsPoint(ring, lat, lng)) return true;
    }
    return false;
  }

  /// Standard even-odd ray-casting point-in-polygon test (PNPOLY).
  static bool _ringContainsPoint(List<LatLngPoint> ring, double lat, double lng) {
    var inside = false;
    for (var i = 0, j = ring.length - 1; i < ring.length; j = i++) {
      final yi = ring[i].latitude, xi = ring[i].longitude;
      final yj = ring[j].latitude, xj = ring[j].longitude;
      final crosses = (yi > lat) != (yj > lat);
      if (crosses && lng < (xj - xi) * (lat - yi) / (yj - yi) + xi) {
        inside = !inside;
      }
    }
    return inside;
  }

  /// Whether a position is close enough to the service to centre the map on it.
  bool isNearService(double lat, double lng) {
    final c = center;
    if (c == null) return true;
    return GeoUtils.distanceMeters(fromLat: c.latitude, fromLng: c.longitude, toLat: lat, toLng: lng) <=
        farFromServiceMeters;
  }

  static List<LatLngPoint> _ring(Object? coordinates) {
    final points = <LatLngPoint>[];
    if (coordinates is List) {
      for (final coord in coordinates) {
        // GeoJSON coordinates are [longitude, latitude].
        if (coord is List && coord.length >= 2) {
          points.add(LatLngPoint((coord[1] as num).toDouble(), (coord[0] as num).toDouble()));
        }
      }
    }
    return points;
  }

  static List<LatLngPoint> _lineCoordinates(Object? coordinates) => _ring(coordinates);

  /// Outer ring of every polygon component, for either a `Polygon` (one ring
  /// list) or `MultiPolygon` (list of ring lists) GeoJSON geometry.
  static List<List<LatLngPoint>> _polygonShapes(Object? area) {
    if (area is! Map) return const [];
    final coordinates = area['coordinates'];
    if (coordinates is! List || coordinates.isEmpty) return const [];
    switch (area['type']) {
      case 'Polygon':
        final outer = _ring(coordinates.first);
        return outer.length >= 3 ? [outer] : const [];
      case 'MultiPolygon':
        final shapes = <List<LatLngPoint>>[];
        for (final polygon in coordinates) {
          if (polygon is List && polygon.isNotEmpty) {
            final outer = _ring(polygon.first);
            if (outer.length >= 3) shapes.add(outer);
          }
        }
        return shapes;
      default:
        return const [];
    }
  }

  factory RouteConfig.fromJson(Map<String, dynamic> json) {
    final route = json['route_geojson'];
    final area = json['service_area_geojson'];
    final centerJson = json['center'];
    final officeJson = json['office'];
    return RouteConfig(
      id: json['id'] as String,
      name: json['name'] as String? ?? '',
      nameAr: json['name_ar'] as String? ?? json['name'] as String? ?? '',
      fromArea: json['from_area'] as String? ?? '',
      fromAreaAr: json['from_area_ar'] as String? ?? json['from_area'] as String? ?? '',
      toArea: json['to_area'] as String? ?? '',
      toAreaAr: json['to_area_ar'] as String? ?? json['to_area'] as String? ?? '',
      isActive: json['is_active'] as bool? ?? true,
      corridorWidthM: (json['corridor_width_m'] as num?)?.toInt() ?? 1500,
      corridorValidationEnabled: json['corridor_validation_enabled'] as bool? ?? false,
      serviceAreaWidthM: (json['service_area_width_m'] as num?)?.toInt() ?? 300,
      mapPaddingM: (json['map_padding_m'] as num?)?.toInt() ?? 150,
      requestTtlMin: (json['request_ttl_min'] as num?)?.toInt() ?? 20,
      ackTtlMin: (json['ack_ttl_min'] as num?)?.toInt() ?? 15,
      defaultZoom: (json['default_zoom'] as num?)?.toDouble() ?? 15.0,
      minZoom: (json['min_zoom'] as num?)?.toDouble() ?? 13.0,
      maxZoom: (json['max_zoom'] as num?)?.toDouble() ?? 19.0,
      mapPaddingPixels: (json['map_padding_pixels'] as num?)?.toDouble() ?? 24.0,
      version: (json['version'] as num?)?.toInt() ?? 1,
      routeVerified: json['route_verified'] as bool? ?? false,
      bounds: json['bounds'] is Map ? RouteBounds.fromJson(Map<String, dynamic>.from(json['bounds'] as Map)) : null,
      polylinePoints: route is Map ? _lineCoordinates(route['coordinates']) : const [],
      serviceAreaShapes: _polygonShapes(area),
      configuredCenter: centerJson is Map
          ? LatLngPoint((centerJson['lat'] as num).toDouble(), (centerJson['lng'] as num).toDouble())
          : null,
      officePoint: officeJson is Map
          ? LatLngPoint((officeJson['lat'] as num).toDouble(), (officeJson['lng'] as num).toDouble())
          : null,
    );
  }

  static List<List<double>> _toCoordinates(List<LatLngPoint> points) =>
      [for (final p in points) [p.longitude, p.latitude]];

  Map<String, dynamic>? _serviceAreaGeojson() {
    if (serviceAreaShapes.isEmpty) return null;
    if (serviceAreaShapes.length == 1) {
      return {'type': 'Polygon', 'coordinates': [_toCoordinates(serviceAreaShapes.first)]};
    }
    return {
      'type': 'MultiPolygon',
      'coordinates': [for (final shape in serviceAreaShapes) [_toCoordinates(shape)]],
    };
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'name_ar': nameAr,
        'from_area': fromArea,
        'from_area_ar': fromAreaAr,
        'to_area': toArea,
        'to_area_ar': toAreaAr,
        'is_active': isActive,
        'corridor_width_m': corridorWidthM,
        'corridor_validation_enabled': corridorValidationEnabled,
        'service_area_width_m': serviceAreaWidthM,
        'map_padding_m': mapPaddingM,
        'request_ttl_min': requestTtlMin,
        'ack_ttl_min': ackTtlMin,
        'default_zoom': defaultZoom,
        'min_zoom': minZoom,
        'max_zoom': maxZoom,
        'map_padding_pixels': mapPaddingPixels,
        'version': version,
        'route_verified': routeVerified,
        'route_geojson': polylinePoints.isEmpty
            ? null
            : {'type': 'LineString', 'coordinates': _toCoordinates(polylinePoints)},
        'service_area_geojson': _serviceAreaGeojson(),
        'bounds': bounds?.toJson(),
        if (configuredCenter != null)
          'center': {'lat': configuredCenter!.latitude, 'lng': configuredCenter!.longitude},
        if (officePoint != null) 'office': {'lat': officePoint!.latitude, 'lng': officePoint!.longitude},
      };
}
