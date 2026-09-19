import '../models/enums.dart';
import '../models/profile.dart';

abstract class DriverRepository {
  Future<Driver?> getByUserAndService({
    required String userId,
    required String serviceId,
  });

  Future<Driver> upsertSetup({
    required String userId,
    required String serviceId,
    required String vehicleNumber,
    required int seats,
  });

  Stream<List<Driver>> watchActiveForService(
    String serviceId, {
    Direction? direction,
  });

  Future<Driver> startService({
    required Driver driver,
    required double latitude,
    required double longitude,
    Direction? direction,
  });

  Future<Driver> updateDirection({
    required String driverId,
    required Direction direction,
  });

  Future<Driver> updateLocation({
    required String driverId,
    required double latitude,
    required double longitude,
    required int availableSeats,
    double? heading,
  });

  Future<Driver> updateSeats({
    required String driverId,
    required int seats,
  });

  Future<Driver> endService(String driverId);

  /// "أنا جاي" / "إلغاء التوجه": server-confirmed, returns the updated request.
  Future<PassengerRequest> approachPassenger(String requestId);
  Future<PassengerRequest> cancelApproach(String requestId);

  Future<void> disposeWatch();
}
