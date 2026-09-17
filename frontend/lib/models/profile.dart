import 'enums.dart';

export 'app_user.dart';
export 'driver.dart';
export 'lat_lng_point.dart';
export 'passenger_request.dart';
export 'pickup_route.dart';
export 'route_config.dart';
export 'service_route.dart';

class Profile {
  const Profile({
    required this.id,
    this.fullName = 'راكب',
    this.phone,
    this.role,
    this.isGuest = false,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String fullName;
  final String? phone;
  final AppRole? role;
  final bool isGuest;
  final DateTime createdAt;
  final DateTime updatedAt;

  factory Profile.fromJson(Map<String, dynamic> json) {
    return Profile(
      id: json['id'] as String,
      fullName: json['full_name'] as String? ?? 'راكب',
      phone: json['phone'] as String?,
      role: AppRoleX.fromValue(json['role'] as String?),
      isGuest: json['is_guest'] as bool? ?? false,
      createdAt: DateTime.tryParse(json['created_at'] as String? ?? '') ??
          DateTime.now(),
      updatedAt: DateTime.tryParse(json['updated_at'] as String? ?? '') ??
          DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'full_name': fullName,
        'phone': phone,
        'role': role?.value,
        'is_guest': isGuest,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  Profile copyWith({
    String? fullName,
    String? phone,
    AppRole? role,
    bool? isGuest,
  }) {
    return Profile(
      id: id,
      fullName: fullName ?? this.fullName,
      phone: phone ?? this.phone,
      role: role ?? this.role,
      isGuest: isGuest ?? this.isGuest,
      createdAt: createdAt,
      updatedAt: DateTime.now(),
    );
  }
}
