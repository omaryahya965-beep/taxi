import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/network/api_exception.dart';
import '../core/utils/reroute_policy.dart';
import '../models/enums.dart';
import '../models/profile.dart';
import 'auth_provider.dart';
import 'passenger_provider.dart';
import 'pickup_navigation_provider.dart';

/// Passenger ETA refreshes are cheaper than driver navigation needs: the
/// passenger only needs a distance/time estimate, not turn accuracy.
final passengerEtaPolicyProvider = Provider<ReroutePolicy>(
  (ref) => const ReroutePolicy(
    offRouteMeters: 120,
    movedMeters: 200,
    maxRouteAge: Duration(seconds: 60),
    minMoveForStaleMeters: 20,
    minInterval: Duration(seconds: 20),
  ),
);

@immutable
class AcknowledgedPickup {
  const AcknowledgedPickup({required this.requestId, required this.driverId, this.driverPosition});

  final String requestId;
  final String driverId;

  /// Live position of the acknowledging driver (from the fleet stream).
  final LatLngPoint? driverPosition;

  static AcknowledgedPickup? of(PassengerSession s) {
    final req = s.myRequest;
    if (req == null || req.status != RequestStatus.acknowledged || !req.isActive || req.acknowledgedBy == null) {
      return null;
    }
    LatLngPoint? position;
    for (final d in s.drivers) {
      if (d.id == req.acknowledgedBy && d.latitude != null && d.longitude != null) {
        position = LatLngPoint(d.latitude!, d.longitude!);
      }
    }
    return AcknowledgedPickup(requestId: req.id, driverId: req.acknowledgedBy!, driverPosition: position);
  }

  @override
  bool operator ==(Object other) =>
      other is AcknowledgedPickup &&
      other.requestId == requestId &&
      other.driverId == driverId &&
      other.driverPosition == driverPosition;

  @override
  int get hashCode => Object.hash(requestId, driverId, driverPosition);
}

@immutable
class PassengerEtaState {
  const PassengerEtaState({this.requestId, this.route, this.failed = false});

  final String? requestId;
  final PickupRoute? route;
  final bool failed;

  bool get active => requestId != null;
}

/// "السائق جاي إليك": distance/ETA (and a light route line) while the
/// passenger's request is acknowledged. Refreshed when the driver's live
/// position makes the estimate stale, never on a timer loop.
class PassengerEtaController extends Notifier<PassengerEtaState> {
  Timer? _retryTimer;
  int _failures = 0;
  DateTime? _lastAttemptAt;
  bool _inFlight = false;
  int _session = 0;

  @override
  PassengerEtaState build() {
    ref.onDispose(_cancelRetry);
    ref.listen<AcknowledgedPickup?>(
      passengerControllerProvider.select(AcknowledgedPickup.of),
      (_, next) => _onPickup(next),
    );
    final initial = AcknowledgedPickup.of(ref.read(passengerControllerProvider));
    if (initial != null) Future.microtask(() => _onPickup(initial));
    return const PassengerEtaState();
  }

  void _onPickup(AcknowledgedPickup? pickup) {
    if (pickup == null) {
      _reset();
      state = const PassengerEtaState();
      return;
    }
    if (pickup.requestId != state.requestId) {
      _reset();
      state = PassengerEtaState(requestId: pickup.requestId);
      unawaited(_refresh());
      return;
    }
    final position = pickup.driverPosition;
    if (position == null || _inFlight || _retryTimer != null) return;
    final reason = ref.read(passengerEtaPolicyProvider).evaluate(
          route: state.route,
          position: position,
          now: ref.read(navigationClockProvider)(),
          lastAttemptAt: _lastAttemptAt,
        );
    if (reason != null) unawaited(_refresh());
  }

  void _reset() {
    _session++;
    _cancelRetry();
    _failures = 0;
    _lastAttemptAt = null;
    _inFlight = false;
  }

  Future<void> _refresh() async {
    final requestId = state.requestId;
    if (requestId == null || _inFlight) return;
    final session = _session;
    _inFlight = true;
    _lastAttemptAt = ref.read(navigationClockProvider)();
    try {
      final route = await ref.read(navigationRepositoryProvider).pickupRoute(requestId);
      if (session != _session) return;
      _failures = 0;
      state = PassengerEtaState(requestId: requestId, route: route);
    } catch (e) {
      if (session != _session) return;
      state = PassengerEtaState(requestId: requestId, route: state.route, failed: true);
      final permanent = e is ApiException &&
          const {'request_not_found', 'request_not_acknowledged', 'invalid_transition', 'request_expired'}
              .contains(e.code);
      if (!permanent) {
        _failures++;
        _cancelRetry();
        _retryTimer = Timer(routingRetryDelay(_failures), () {
          _retryTimer = null;
          if (session == _session) unawaited(_refresh());
        });
      }
    } finally {
      if (session == _session) _inFlight = false;
    }
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }
}

final passengerEtaProvider =
    NotifierProvider<PassengerEtaController, PassengerEtaState>(PassengerEtaController.new);
