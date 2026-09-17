import '../models/driver_offer.dart';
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

  /// The dispatch offer currently held by this driver, or null.
  ///
  /// Emits on every offer, expiry and withdrawal. Only the holder of a live
  /// offer may acknowledge the passenger in it; the server enforces that, so
  /// this stream drives what is shown, never what is permitted.
  Stream<DriverOffer?> watchOffer();

  /// "تخطي": release the current offer so dispatch tries the next driver.
  Future<void> declineOffer(String requestId);

  Future<PassengerRequest> acknowledgePassenger(String requestId);

  Future<PassengerRequest> pickupPassenger(String requestId);

  Future<void> disposeWatch();
}
