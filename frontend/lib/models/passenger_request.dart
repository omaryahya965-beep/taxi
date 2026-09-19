import 'enums.dart';

/// A passenger's live presence: created by "أنا هون", removed by cancel or
/// expiry. There is no driver assignment, offer, or pickup concept -- that
/// was an earlier dispatch subsystem, since removed entirely.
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
    this.approachingDriverId,
    this.approachingAt,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String passengerId;
  final String serviceId;

  /// The exact presence point, or null when the server withheld it: a
  /// driver only ever receives coordinates for a passenger inside their own
  /// eligible partition (same service/direction, on shift, in the service
  /// area). Every other driver sees the presence exists but never where it
  /// is. The passenger's own view of their own presence always has both.
  final double? latitude;
  final double? longitude;
  final RequestStatus status;
  final Direction? direction;
  final DateTime? expiresAt;

  /// "أنا جاي": the driver who declared they are heading to this passenger, or
  /// null. A lightweight intent signal, not a lifecycle state -- the request is
  /// still just waiting/cancelled/expired. Carried by every realtime update,
  /// so no extra fetch is needed to learn who is coming.
  final String? approachingDriverId;
  final DateTime? approachingAt;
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
  /// "cleared": a partition-wide broadcast withholds it even for a driver
  /// who legitimately already knows it from their own targeted event.
  /// Reapplying such an update must not erase what we already legitimately
  /// have.
  PassengerRequest withLocationPreservedFrom(PassengerRequest? previous) {
    if (hasLocation) return this;
    if (previous == null || !previous.hasLocation) return this;
    return copyWith(latitude: previous.latitude, longitude: previous.longitude);
  }

  bool isFresh({DateTime? now, int expiryHours = 2}) {
    if (status != RequestStatus.waiting) return false;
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
      approachingDriverId: json['approaching_driver_id'] as String?,
      approachingAt: DateTime.tryParse(json['approaching_at'] as String? ?? ''),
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
        'approaching_driver_id': approachingDriverId,
        'approaching_at': approachingAt?.toIso8601String(),
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  PassengerRequest copyWith({
    RequestStatus? status,
    Direction? direction,
    DateTime? expiresAt,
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
      approachingDriverId: approachingDriverId,
      approachingAt: approachingAt,
      createdAt: createdAt,
      updatedAt: DateTime.now(),
    );
  }
}
