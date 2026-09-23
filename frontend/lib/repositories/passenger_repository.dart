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

  /// Liveness pulse for a WAITING request (~every 20-30s from the client).
  /// Throws on 409 (already expired/cancelled/not found) -- the caller
  /// should stop heartbeating and reconcile rather than retry.
  Future<void> heartbeat(String requestId);

  Future<void> disposeWatch();
}
