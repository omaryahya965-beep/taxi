import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/utils/gps_write_gate.dart';

void main() {
  final t0 = DateTime.utc(2026, 1, 1, 12);

  GpsWriteGate written() => GpsWriteGate()..markWritten(latitude: 31.9, longitude: 35.2, now: t0);

  test('writes first point immediately', () {
    expect(GpsWriteGate().shouldWrite(latitude: 31.9, longitude: 35.2, now: t0), isTrue);
  });

  test('never writes faster than the minimum interval, even when moving', () {
    expect(
      written().shouldWrite(latitude: 31.901, longitude: 35.2, now: t0.add(const Duration(seconds: 2))),
      isFalse,
    );
  });

  test('moving driver writes promptly', () {
    // ~111 m north after 5 s
    expect(
      written().shouldWrite(latitude: 31.901, longitude: 35.2, now: t0.add(const Duration(seconds: 5))),
      isTrue,
    );
  });

  test('small real movement is written after the max interval', () {
    // ~11 m: above GPS jitter, below the "moving" threshold
    final gate = written();
    expect(gate.shouldWrite(latitude: 31.9001, longitude: 35.2, now: t0.add(const Duration(seconds: 10))), isFalse);
    expect(gate.shouldWrite(latitude: 31.9001, longitude: 35.2, now: t0.add(const Duration(seconds: 16))), isTrue);
  });

  test('stationary driver only sends a sparse heartbeat', () {
    final gate = written();
    // jitter of ~3 m is ignored
    expect(gate.shouldWrite(latitude: 31.90003, longitude: 35.2, now: t0.add(const Duration(seconds: 30)), heartbeat: true), isFalse);
    expect(gate.shouldWrite(latitude: 31.9, longitude: 35.2, now: t0.add(const Duration(seconds: 46)), heartbeat: true), isTrue);
  });

  test('heartbeat stays well inside the server visibility window', () {
    final gate = GpsWriteGate();
    expect(gate.stationaryHeartbeat + GpsWriteGate.heartbeatCheckInterval, lessThan(const Duration(seconds: 90)));
  });
}
