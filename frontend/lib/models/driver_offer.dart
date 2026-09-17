import 'passenger_request.dart';

/// A passenger the server has offered to *this* driver, exclusively.
///
/// An offer is permission to accept, not an acceptance: while it is live no
/// other driver can take the passenger, and when it lapses this driver can no
/// longer take them either. The server is the only authority on both.
class DriverOffer {
  const DriverOffer({
    required this.id,
    required this.requestId,
    required this.expiresAt,
    this.rank = 1,
    this.etaSeconds,
    this.distanceMeters,
    this.rankingSource = 'osrm_table',
    this.request,
  });

  final String id;
  final String requestId;
  final DateTime expiresAt;
  final int rank;

  /// Road travel time to the passenger. Null when the router was unavailable
  /// and ranking fell back to straight-line distance.
  final int? etaSeconds;
  final int? distanceMeters;
  final String rankingSource;

  /// The passenger being offered, when the server sent it alongside.
  final PassengerRequest? request;

  bool get isLive => DateTime.now().toUtc().isBefore(expiresAt.toUtc());

  Duration get remaining {
    final left = expiresAt.toUtc().difference(DateTime.now().toUtc());
    return left.isNegative ? Duration.zero : left;
  }

  /// True when the ETA is a real road estimate rather than a fallback.
  bool get hasRoadEta => etaSeconds != null && rankingSource == 'osrm_table';

  static DriverOffer? tryFromJson(Map<String, dynamic>? json, {Map<String, dynamic>? request}) {
    if (json == null) return null;
    final id = json['id'] ?? json['offer_id'];
    final requestId = json['request_id'];
    final expires = DateTime.tryParse(json['expires_at'] as String? ?? '');
    if (id is! String || requestId is! String || expires == null) return null;
    PassengerRequest? parsed;
    final requestJson = request ?? (json['request'] as Map?)?.cast<String, dynamic>();
    if (requestJson != null) {
      try {
        parsed = PassengerRequest.fromJson(requestJson);
      } catch (_) {
        parsed = null;
      }
    }
    return DriverOffer(
      id: id,
      requestId: requestId,
      expiresAt: expires,
      rank: (json['rank'] as num?)?.toInt() ?? 1,
      etaSeconds: (json['eta_seconds'] as num?)?.round(),
      distanceMeters: (json['distance_m'] as num?)?.round(),
      rankingSource: json['ranking_source'] as String? ?? 'osrm_table',
      request: parsed,
    );
  }
}
