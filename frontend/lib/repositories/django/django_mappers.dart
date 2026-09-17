import '../../models/enums.dart';
import '../../models/profile.dart';

/// Translates Django API JSON into the app's existing models so the UI and
/// controllers stay backend-agnostic.
class DjangoMappers {
  DjangoMappers._();

  static PassengerRequest passengerRequest(Map<String, dynamic> json) {
    return PassengerRequest.fromJson({
      ...json,
      // Drivers never receive passenger identity from the server.
      'passenger_id': json['passenger_id'] ?? '',
    });
  }

  /// Server status is offline/online/busy; the app shows seat-based availability.
  static DriverStatus driverStatus(String? status, int seats) {
    if (status == null || status == 'offline') return DriverStatus.offline;
    return DriverStatusX.fromSeats(seats);
  }

  static Driver driver(Map<String, dynamic> json, {String? fallbackServiceId}) {
    final seats = (json['available_seats'] as num?)?.toInt() ?? 0;
    return Driver.fromJson({
      ...json,
      'user_id': json['user_id'] ?? '',
      'service_id': json['service_id'] ?? fallbackServiceId ?? '',
      'status': driverStatus(json['status'] as String?, seats).value,
      'available_seats': seats,
    });
  }

  static ServiceRoute serviceRoute(Map<String, dynamic> json) {
    return ServiceRoute.fromJson(_legacyServiceKeys(json));
  }

  static RouteConfig routeConfig(Map<String, dynamic> json) {
    return RouteConfig.fromJson(_legacyServiceKeys(json));
  }

  static Map<String, dynamic> _legacyServiceKeys(Map<String, dynamic> json) {
    return {
      ...json,
      'name': json['name_en'] ?? json['name_ar'] ?? '',
      'from_area': json['start_name_en'] ?? json['start_name'] ?? '',
      'from_area_ar': json['start_name'] ?? '',
      'to_area': json['end_name_en'] ?? json['end_name'] ?? '',
      'to_area_ar': json['end_name'] ?? '',
    };
  }
}
