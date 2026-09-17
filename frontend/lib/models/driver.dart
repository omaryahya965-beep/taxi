import 'enums.dart';

class Driver {
  const Driver({
    required this.id,
    required this.userId,
    required this.serviceId,
    required this.vehicleNumber,
    required this.status,
    required this.availableSeats,
    this.direction,
    this.latitude,
    this.longitude,
    this.heading,
    this.lastSeen,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String userId;
  final String serviceId;
  final String vehicleNumber;
  final DriverStatus status;
  final int availableSeats;
  final Direction? direction;
  final double? latitude;
  final double? longitude;

  /// Direction of travel, degrees clockwise from north (null when unknown).
  final double? heading;
  final DateTime? lastSeen;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool isActiveNow({DateTime? now, int staleSeconds = 90}) {
    if (status == DriverStatus.offline) return false;
    if (lastSeen == null) return false;
    final t = now ?? DateTime.now().toUtc();
    return t.difference(lastSeen!.toUtc()).inSeconds <= staleSeconds;
  }

  factory Driver.fromJson(Map<String, dynamic> json) {
    return Driver(
      id: json['id'] as String,
      userId: json['user_id'] as String,
      serviceId: json['service_id'] as String,
      vehicleNumber: json['vehicle_number'] as String? ?? '',
      status: DriverStatusX.fromValue(json['status'] as String?),
      availableSeats: json['available_seats'] as int? ?? 0,
      direction: DirectionX.fromValue(json['direction'] as String?),
      latitude: (json['latitude'] as num?)?.toDouble(),
      longitude: (json['longitude'] as num?)?.toDouble(),
      heading: (json['heading'] as num?)?.toDouble(),
      lastSeen: DateTime.tryParse(json['last_seen'] as String? ?? ''),
      createdAt: DateTime.tryParse(json['created_at'] as String? ?? '') ??
          DateTime.now(),
      updatedAt: DateTime.tryParse(json['updated_at'] as String? ?? '') ??
          DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'user_id': userId,
        'service_id': serviceId,
        'vehicle_number': vehicleNumber,
        'status': status.value,
        'available_seats': availableSeats,
        'direction': direction?.value,
        'latitude': latitude,
        'longitude': longitude,
        'heading': heading,
        'last_seen': lastSeen?.toIso8601String(),
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  Driver copyWith({
    String? vehicleNumber,
    DriverStatus? status,
    int? availableSeats,
    Direction? direction,
    double? latitude,
    double? longitude,
    double? heading,
    DateTime? lastSeen,
    String? serviceId,
  }) {
    return Driver(
      id: id,
      userId: userId,
      serviceId: serviceId ?? this.serviceId,
      vehicleNumber: vehicleNumber ?? this.vehicleNumber,
      status: status ?? this.status,
      availableSeats: availableSeats ?? this.availableSeats,
      direction: direction ?? this.direction,
      latitude: latitude ?? this.latitude,
      longitude: longitude ?? this.longitude,
      heading: heading ?? this.heading,
      lastSeen: lastSeen ?? this.lastSeen,
      createdAt: createdAt,
      updatedAt: DateTime.now(),
    );
  }
}
