class ServiceRoute {
  const ServiceRoute({
    required this.id,
    required this.name,
    required this.nameAr,
    required this.fromArea,
    required this.fromAreaAr,
    required this.toArea,
    required this.toAreaAr,
    required this.isActive,
    this.direction = 'both',
    this.corridorWidthM = 1500,
    this.corridorValidationEnabled = false,
    this.requestTtlMin = 20,
    this.ackTtlMin = 15,
    this.version = 1,
  });

  final String id;
  final String name;
  final String nameAr;
  final String fromArea;
  final String fromAreaAr;
  final String toArea;
  final String toAreaAr;
  final bool isActive;
  final String direction;
  final int corridorWidthM;
  final bool corridorValidationEnabled;
  final int requestTtlMin;
  final int ackTtlMin;
  final int version;

  /// Labels always come from the Service record, never from any per-line
  /// special case here: a new line is named entirely from backend data.
  String get displayNameAr => nameAr.isNotEmpty ? nameAr : name;

  String get displayToAreaAr => toAreaAr.isNotEmpty ? toAreaAr : toArea;

  factory ServiceRoute.fromJson(Map<String, dynamic> json) {
    return ServiceRoute(
      id: json['id'] as String,
      name: json['name'] as String? ?? '',
      nameAr: json['name_ar'] as String? ?? json['name'] as String? ?? '',
      fromArea: json['from_area'] as String? ?? '',
      fromAreaAr:
          json['from_area_ar'] as String? ?? json['from_area'] as String? ?? '',
      toArea: json['to_area'] as String? ?? '',
      toAreaAr: json['to_area_ar'] as String? ?? json['to_area'] as String? ?? '',
      isActive: json['is_active'] as bool? ?? true,
      direction: json['direction'] as String? ?? 'both',
      corridorWidthM: (json['corridor_width_m'] as num?)?.toInt() ?? 1500,
      corridorValidationEnabled:
          json['corridor_validation_enabled'] as bool? ?? false,
      requestTtlMin: (json['request_ttl_min'] as num?)?.toInt() ?? 20,
      ackTtlMin: (json['ack_ttl_min'] as num?)?.toInt() ?? 15,
      version: (json['version'] as num?)?.toInt() ?? 1,
    );
  }
}
