import 'lat_lng_point.dart';

/// Dynamic PICKUP route: acknowledging driver → passenger waiting point.
///
/// Never confused with the fixed SERVICE route ([RouteConfig.polylinePoints]):
/// it only exists while a request is acknowledged and is discarded on any
/// terminal state.
class PickupRoute {
  const PickupRoute({
    required this.requestId,
    required this.points,
    required this.distanceM,
    required this.durationS,
    required this.origin,
    required this.destination,
    required this.generatedAt,
    required this.receivedAt,
  });

  factory PickupRoute.fromJson(Map<String, dynamic> json, {DateTime? receivedAt}) {
    final coords = (json['geometry'] as Map)['coordinates'] as List;
    LatLngPoint point(Object? raw) {
      final m = raw as Map;
      return LatLngPoint((m['lat'] as num).toDouble(), (m['lng'] as num).toDouble());
    }

    return PickupRoute(
      requestId: json['request_id'] as String,
      // GeoJSON [lng, lat]
      points: List.unmodifiable([
        for (final c in coords) LatLngPoint(((c as List)[1] as num).toDouble(), (c[0] as num).toDouble()),
      ]),
      distanceM: (json['distance_m'] as num).toDouble(),
      durationS: (json['duration_s'] as num).toDouble(),
      origin: point(json['origin']),
      destination: point(json['destination']),
      generatedAt: DateTime.parse(json['generated_at'] as String),
      receivedAt: receivedAt ?? DateTime.now(),
    );
  }

  final String requestId;
  final List<LatLngPoint> points;
  final double distanceM;
  final double durationS;

  /// Driver position the server routed from.
  final LatLngPoint origin;
  final LatLngPoint destination;
  final DateTime generatedAt;

  /// Local receive time (used for age-based rerouting; immune to clock skew).
  final DateTime receivedAt;
}
