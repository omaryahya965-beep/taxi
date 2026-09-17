import '../models/enums.dart';

abstract class DriverReportRepository {
  Future<void> create({
    required String driverId,
    required String serviceId,
    required ReportType type,
    double? latitude,
    double? longitude,
  });
}
