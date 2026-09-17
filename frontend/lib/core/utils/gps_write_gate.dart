import 'validators.dart';

/// Decides when a driver GPS fix is worth sending to the backend.
///
/// * Moving: write as soon as the driver moved [movingDistanceMeters] and at
///   least [minInterval] passed, so markers track the car closely.
/// * Slow / small moves: write at most every [maxInterval] if the position
///   changed by more than GPS jitter ([jitterMeters]).
/// * Stationary: only a heartbeat every [stationaryHeartbeat], which keeps the
///   driver inside the server's 90 s visibility window.
class GpsWriteGate {
  GpsWriteGate({
    this.minInterval = const Duration(seconds: 4),
    this.maxInterval = const Duration(seconds: 15),
    this.stationaryHeartbeat = const Duration(seconds: 45),
    this.movingDistanceMeters = 25.0,
    this.jitterMeters = 8.0,
  });

  /// How often the controller asks the gate whether a heartbeat is due.
  static const heartbeatCheckInterval = Duration(seconds: 15);

  final Duration minInterval;
  final Duration maxInterval;
  final Duration stationaryHeartbeat;
  final double movingDistanceMeters;
  final double jitterMeters;

  DateTime? _lastWrite;
  double? _lastLat;
  double? _lastLng;

  bool shouldWrite({
    required double latitude,
    required double longitude,
    required DateTime now,
    bool heartbeat = false,
  }) {
    final last = _lastWrite;
    if (last == null || _lastLat == null || _lastLng == null) return true;
    final elapsed = now.difference(last);
    if (elapsed < minInterval) return false;

    final moved = GeoUtils.distanceMeters(
      fromLat: _lastLat!,
      fromLng: _lastLng!,
      toLat: latitude,
      toLng: longitude,
    );
    if (moved >= movingDistanceMeters) return true;
    if (moved >= jitterMeters && elapsed >= maxInterval) return true;
    return elapsed >= stationaryHeartbeat;
  }

  void markWritten({
    required double latitude,
    required double longitude,
    required DateTime now,
  }) {
    _lastWrite = now;
    _lastLat = latitude;
    _lastLng = longitude;
  }

  void reset() {
    _lastWrite = null;
    _lastLat = null;
    _lastLng = null;
  }
}
