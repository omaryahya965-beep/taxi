import 'dart:async';

import 'package:service_map/core/network/api_exception.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/driver_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/repositories/navigation_repository.dart';

import '../django/fakes.dart';

const passengerPoint = LatLngPoint(31.905, 35.204);
const driverStart = LatLngPoint(31.905, 35.190);

class FakeDriverController extends DriverController {
  FakeDriverController(this.initial);

  final DriverSession initial;
  int syncCalls = 0;

  @override
  DriverSession build() => initial;

  void emit(DriverSession next) => state = next;

  @override
  Future<void> syncLocationNow() async => syncCalls++;
}

class FakePassengerController extends PassengerController {
  FakePassengerController(this.initial);

  final PassengerSession initial;

  @override
  PassengerSession build() => initial;

  void emit(PassengerSession next) => state = next;
}

/// Records calls; each call consumes the next scripted outcome.
class FakeNavigationRepository implements NavigationRepository {
  final calls = <String>[];
  final outcomes = <Object Function(String requestId)>[];
  Completer<void>? gate;

  @override
  Future<PickupRoute> pickupRoute(String requestId) async {
    calls.add(requestId);
    if (gate != null) await gate!.future;
    final outcome = outcomes.isEmpty ? okRoute : outcomes.removeAt(0);
    final result = outcome(requestId);
    if (result is PickupRoute) return result;
    throw result;
  }
}

PickupRoute okRoute(String requestId, {LatLngPoint origin = driverStart, double distance = 1300, double duration = 245}) {
  return PickupRoute(
    requestId: requestId,
    points: [origin, const LatLngPoint(31.905, 35.197), passengerPoint],
    distanceM: distance,
    durationS: duration,
    origin: origin,
    destination: passengerPoint,
    generatedAt: DateTime.now(),
    receivedAt: DateTime.now(),
  );
}

ApiException routingDown() =>
    const ApiException('تعذر تحديث مسار الوصول', code: 'routing_unavailable', statusCode: 503);

Driver me({LatLngPoint position = driverStart}) {
  final now = DateTime.now().toUtc();
  return Driver(
    id: 'driver-me',
    userId: 'user-me',
    serviceId: 'svc-1',
    vehicleNumber: 'R-101',
    status: DriverStatus.available,
    availableSeats: 4,
    direction: Direction.aToB,
    latitude: position.latitude,
    longitude: position.longitude,
    lastSeen: now,
    createdAt: now,
    updatedAt: now,
  );
}

PassengerRequest acknowledgedRequest({String id = 'req-1', String by = 'driver-me'}) =>
    DjangoMappers.passengerRequest(requestJson(
      id: id,
      status: 'acknowledged',
      acknowledgedBy: by,
      latitude: passengerPoint.latitude,
      longitude: passengerPoint.longitude,
      passengerId: 'guest-1',
    ));

PassengerRequest waitingRequest({String id = 'req-1', bool hasPendingOffer = false}) =>
    DjangoMappers.passengerRequest(requestJson(
      id: id,
      latitude: passengerPoint.latitude,
      longitude: passengerPoint.longitude,
      passengerId: 'guest-1',
      hasPendingOffer: hasPendingOffer,
    ));

DriverSession driverSession({
  List<PassengerRequest> acknowledged = const [],
  List<PassengerRequest> waiting = const [],
  LatLngPoint gps = driverStart,
  double? heading,
}) =>
    DriverSession(
      driver: me(position: gps),
      tracking: true,
      waiting: waiting,
      acknowledged: acknowledged,
      liveGps: gps,
      heading: heading,
    );

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));
