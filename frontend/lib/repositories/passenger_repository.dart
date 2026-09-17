import '../models/enums.dart';
import '../models/profile.dart';

abstract class PassengerRepository {
  Future<PassengerRequest?> activeFor({
    required String passengerId,
    required String serviceId,
    Direction? direction,
  });

  /// Driver: active requests in the driver's partition.
  /// Passenger: the passenger's own active request(s) for [direction].
  Stream<List<PassengerRequest>> watchWaiting(
    String serviceId, {
    Direction? direction,
  });

  Future<PassengerRequest> waitHere({
    required String passengerId,
    required String serviceId,
    required double latitude,
    required double longitude,
    Direction? direction,
  });

  Future<void> cancel(String requestId);

  Future<void> disposeWatch();
}
