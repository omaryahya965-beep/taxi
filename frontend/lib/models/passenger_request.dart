import 'enums.dart';

class PassengerRequest {
  const PassengerRequest({
    required this.id,
    required this.passengerId,
    required this.serviceId,
    required this.latitude,
    required this.longitude,
    required this.status,
    this.direction,
    this.expiresAt,
    this.acknowledgedBy,
    this.acknowledgedAt,
    this.pickedUpAt,
    this.routeProgress,
    this.hasPendingOffer = false,
    this.previouslyOfferedToMe = false,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String passengerId;
  final String serviceId;

  /// The exact pickup point, or null when the server withheld it: a driver
  /// only ever receives coordinates for a request they hold the active offer
  /// for (or, once accepted, that they themselves accepted). Every other
  /// driver sees the request exists but never where it is. The passenger's
  /// own view of their own request always has both.
  final double? latitude;
  final double? longitude;
  final RequestStatus status;
  final Direction? direction;
  final DateTime? expiresAt;
  final String? acknowledgedBy;
  final DateTime? acknowledgedAt;
  final DateTime? pickedUpAt;
  final double? routeProgress;

  /// Whether *some* driver currently holds a live dispatch offer for this
  /// request. Never says which driver -- that stays private -- so a driver
  /// who does not hold it can tell "someone else has this right now" apart
  /// from "nobody has this yet".
  final bool hasPendingOffer;

  /// True when this driver once held (and lost, via timeout or decline) an
  /// offer for this still-waiting request -- the precondition for manually
  /// claiming it via the same "أنا جاي" action, bypassing whoever currently
  /// holds the automatic offer (see docs/DISPATCH.md "Manual claim"). Always
  /// false once acknowledged, and false for the current offer holder (that
  /// is a normal accept, not a manual claim).
  final bool previouslyOfferedToMe;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isExpired {
    if (expiresAt != null) {
      return DateTime.now().toUtc().isAfter(expiresAt!.toUtc());
    }
    return false;
  }

  bool get isActive => status.isActive && !isExpired;

  /// True once a location has actually been disclosed to this viewer.
  bool get hasLocation => latitude != null && longitude != null;

  /// A null location on the wire means "not disclosed to you", never
  /// "cleared": a partition-wide broadcast withholds it even for the driver
  /// who legitimately already knows it from their own targeted offer event or
  /// accept response. Reapplying such an update must not erase what we
  /// already legitimately have.
  PassengerRequest withLocationPreservedFrom(PassengerRequest? previous) {
    if (hasLocation) return this;
    if (previous == null || !previous.hasLocation) return this;
    return copyWith(latitude: previous.latitude, longitude: previous.longitude);
  }

  bool isFresh({DateTime? now, int expiryHours = 2}) {
    if (status != RequestStatus.waiting &&
        status != RequestStatus.acknowledged) {
      return false;
    }
    if (expiresAt != null) {
      final t = now ?? DateTime.now().toUtc();
      return t.isBefore(expiresAt!.toUtc());
    }
    final t = now ?? DateTime.now().toUtc();
    return t.difference(createdAt.toUtc()) < Duration(hours: expiryHours);
  }

  factory PassengerRequest.fromJson(Map<String, dynamic> json) {
    return PassengerRequest(
      id: json['id'] as String,
      passengerId: json['passenger_id'] as String,
      serviceId: json['service_id'] as String,
      latitude: (json['latitude'] as num?)?.toDouble(),
      longitude: (json['longitude'] as num?)?.toDouble(),
      status: RequestStatusX.fromValue(json['status'] as String?),
      direction: DirectionX.fromValue(json['direction'] as String?),
      expiresAt: DateTime.tryParse(json['expires_at'] as String? ?? ''),
      acknowledgedBy: json['acknowledged_by'] as String?,
      acknowledgedAt:
          DateTime.tryParse(json['acknowledged_at'] as String? ?? ''),
      pickedUpAt: DateTime.tryParse(json['picked_up_at'] as String? ?? ''),
      routeProgress: (json['route_progress'] as num?)?.toDouble(),
      hasPendingOffer: json['has_pending_offer'] as bool? ?? false,
      previouslyOfferedToMe: json['previously_offered_to_me'] as bool? ?? false,
      createdAt: DateTime.tryParse(json['created_at'] as String? ?? '') ??
          DateTime.now(),
      updatedAt: DateTime.tryParse(json['updated_at'] as String? ?? '') ??
          DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'passenger_id': passengerId,
        'service_id': serviceId,
        'latitude': latitude,
        'longitude': longitude,
        'status': status.value,
        'direction': direction?.value,
        'expires_at': expiresAt?.toIso8601String(),
        'acknowledged_by': acknowledgedBy,
        'acknowledged_at': acknowledgedAt?.toIso8601String(),
        'picked_up_at': pickedUpAt?.toIso8601String(),
        'route_progress': routeProgress,
        'has_pending_offer': hasPendingOffer,
        'previously_offered_to_me': previouslyOfferedToMe,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  PassengerRequest copyWith({
    RequestStatus? status,
    Direction? direction,
    DateTime? expiresAt,
    String? acknowledgedBy,
    DateTime? acknowledgedAt,
    DateTime? pickedUpAt,
    double? routeProgress,
    bool? hasPendingOffer,
    bool? previouslyOfferedToMe,
    double? latitude,
    double? longitude,
  }) {
    return PassengerRequest(
      id: id,
      passengerId: passengerId,
      serviceId: serviceId,
      latitude: latitude ?? this.latitude,
      longitude: longitude ?? this.longitude,
      status: status ?? this.status,
      direction: direction ?? this.direction,
      expiresAt: expiresAt ?? this.expiresAt,
      acknowledgedBy: acknowledgedBy ?? this.acknowledgedBy,
      acknowledgedAt: acknowledgedAt ?? this.acknowledgedAt,
      pickedUpAt: pickedUpAt ?? this.pickedUpAt,
      routeProgress: routeProgress ?? this.routeProgress,
      hasPendingOffer: hasPendingOffer ?? this.hasPendingOffer,
      previouslyOfferedToMe: previouslyOfferedToMe ?? this.previouslyOfferedToMe,
      createdAt: createdAt,
      updatedAt: DateTime.now(),
    );
  }
}
