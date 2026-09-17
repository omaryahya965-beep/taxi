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
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String passengerId;
  final String serviceId;
  final double latitude;
  final double longitude;
  final RequestStatus status;
  final Direction? direction;
  final DateTime? expiresAt;
  final String? acknowledgedBy;
  final DateTime? acknowledgedAt;
  final DateTime? pickedUpAt;
  final double? routeProgress;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isExpired {
    if (expiresAt != null) {
      return DateTime.now().toUtc().isAfter(expiresAt!.toUtc());
    }
    return false;
  }

  bool get isActive => status.isActive && !isExpired;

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
      latitude: (json['latitude'] as num).toDouble(),
      longitude: (json['longitude'] as num).toDouble(),
      status: RequestStatusX.fromValue(json['status'] as String?),
      direction: DirectionX.fromValue(json['direction'] as String?),
      expiresAt: DateTime.tryParse(json['expires_at'] as String? ?? ''),
      acknowledgedBy: json['acknowledged_by'] as String?,
      acknowledgedAt:
          DateTime.tryParse(json['acknowledged_at'] as String? ?? ''),
      pickedUpAt: DateTime.tryParse(json['picked_up_at'] as String? ?? ''),
      routeProgress: (json['route_progress'] as num?)?.toDouble(),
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
  }) {
    return PassengerRequest(
      id: id,
      passengerId: passengerId,
      serviceId: serviceId,
      latitude: latitude,
      longitude: longitude,
      status: status ?? this.status,
      direction: direction ?? this.direction,
      expiresAt: expiresAt ?? this.expiresAt,
      acknowledgedBy: acknowledgedBy ?? this.acknowledgedBy,
      acknowledgedAt: acknowledgedAt ?? this.acknowledgedAt,
      pickedUpAt: pickedUpAt ?? this.pickedUpAt,
      routeProgress: routeProgress ?? this.routeProgress,
      createdAt: createdAt,
      updatedAt: DateTime.now(),
    );
  }
}
