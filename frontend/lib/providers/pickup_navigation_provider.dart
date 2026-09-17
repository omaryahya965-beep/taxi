import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/network/api_exception.dart';
import '../core/utils/reroute_policy.dart';
import '../models/profile.dart';
import 'auth_provider.dart';
import 'driver_provider.dart';

/// Injectable clock for navigation timing (tests override it).
final navigationClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

final driverReroutePolicyProvider = Provider<ReroutePolicy>((ref) => const ReroutePolicy());

/// The request this driver is currently driving to: acknowledged by this driver
/// (the most recently acknowledged one if several).
@immutable
class PickupTarget {
  const PickupTarget(this.requestId, this.destination);

  final String requestId;
  final LatLngPoint destination;

  static PickupTarget? of(DriverSession s) {
    final me = s.driver?.id;
    if (me == null) return null;
    PassengerRequest? chosen;
    for (final r in s.acknowledged) {
      if (r.acknowledgedBy != me || !r.isActive) continue;
      if (chosen == null ||
          (r.acknowledgedAt ?? r.updatedAt).isAfter(chosen.acknowledgedAt ?? chosen.updatedAt)) {
        chosen = r;
      }
    }
    // This driver's own accepted passenger always has a disclosed location
    // (see DriverViewRequestSerializer._location_visible): only the location
    // of *other* drivers' passengers is ever withheld.
    return chosen == null || !chosen.hasLocation
        ? null
        : PickupTarget(chosen.id, LatLngPoint(chosen.latitude!, chosen.longitude!));
  }

  @override
  bool operator ==(Object other) =>
      other is PickupTarget && other.requestId == requestId && other.destination == destination;

  @override
  int get hashCode => Object.hash(requestId, destination);
}

@immutable
class PickupNavigationState {
  const PickupNavigationState({
    this.target,
    this.route,
    this.loading = false,
    this.routingFailed = false,
    this.following = false,
    this.fitToken = 0,
  });

  /// Null → normal route map mode.
  final PickupTarget? target;

  /// Latest pickup route (kept while a reroute is in flight or failed).
  final PickupRoute? route;
  final bool loading;

  /// Last routing attempt failed; the UI shows "تعذر تحديث مسار الوصول".
  final bool routingFailed;

  /// Camera follows the driver (after the recenter button); off after the
  /// user pans/zooms.
  final bool following;

  /// Incremented when the camera should frame driver + passenger + route.
  final int fitToken;

  bool get active => target != null;

  PickupNavigationState copyWith({
    PickupRoute? route,
    bool? loading,
    bool? routingFailed,
    bool? following,
    int? fitToken,
  }) {
    return PickupNavigationState(
      target: target,
      route: route ?? this.route,
      loading: loading ?? this.loading,
      routingFailed: routingFailed ?? this.routingFailed,
      following: following ?? this.following,
      fitToken: fitToken ?? this.fitToken,
    );
  }
}

/// Driver pickup navigation: enters when this driver acknowledges a request,
/// leaves on any terminal state (the request disappears from the realtime
/// store), and reroutes only when [ReroutePolicy] says so.
class PickupNavigationController extends Notifier<PickupNavigationState> {
  Timer? _retryTimer;
  int _failures = 0;
  DateTime? _lastAttemptAt;
  bool _inFlight = false;
  int _session = 0;

  /// Routing errors that mean "this request is no longer navigable" rather
  /// than a transient failure: stop retrying and wait for the realtime removal.
  static const _nonRetryableCodes = {
    'request_not_found',
    'request_not_acknowledged',
    'invalid_transition',
    'request_expired',
    'not_request_driver',
    'driver_not_active',
  };

  @override
  PickupNavigationState build() {
    ref.onDispose(_cancelRetry);
    ref.listen<PickupTarget?>(
      driverControllerProvider.select(PickupTarget.of),
      (_, next) => _onTarget(next),
    );
    ref.listen<LatLngPoint?>(
      driverControllerProvider.select((s) => s.liveGps),
      (_, gps) => _onGps(gps),
    );
    final initial = PickupTarget.of(ref.read(driverControllerProvider));
    if (initial != null) Future.microtask(() => _onTarget(initial));
    return const PickupNavigationState();
  }

  DateTime _now() => ref.read(navigationClockProvider)();

  void _onTarget(PickupTarget? target) {
    if (target?.requestId == state.target?.requestId) {
      if (target != null && target.destination != state.target!.destination) {
        // Passenger refreshed their waiting point: route to the new spot.
        state = PickupNavigationState(target: target, following: state.following, fitToken: state.fitToken);
        unawaited(_requestRoute());
      }
      return;
    }
    // New target or navigation ended: drop everything tied to the old request.
    _session++;
    _cancelRetry();
    _failures = 0;
    _lastAttemptAt = null;
    _inFlight = false;
    if (target == null) {
      state = PickupNavigationState(fitToken: state.fitToken);
      return;
    }
    state = PickupNavigationState(target: target, fitToken: state.fitToken + 1);
    unawaited(_requestRoute());
  }

  void _onGps(LatLngPoint? gps) {
    if (gps == null || !state.active || _inFlight || _retryTimer != null) return;
    final reason = ref.read(driverReroutePolicyProvider).evaluate(
          route: state.route,
          position: gps,
          now: _now(),
          lastAttemptAt: _lastAttemptAt,
        );
    if (reason != null) unawaited(_requestRoute());
  }

  Future<void> _requestRoute() async {
    final target = state.target;
    if (target == null || _inFlight) return;
    final session = _session;
    _inFlight = true;
    _lastAttemptAt = _now();
    state = state.copyWith(loading: true);
    try {
      // Route from where the driver is now, not from the last throttled write.
      await ref.read(driverControllerProvider.notifier).syncLocationNow();
      final route = await ref.read(navigationRepositoryProvider).pickupRoute(target.requestId);
      if (session != _session || route.requestId != state.target?.requestId) return;
      final first = state.route == null;
      _failures = 0;
      state = state.copyWith(
        route: route,
        loading: false,
        routingFailed: false,
        fitToken: first ? state.fitToken + 1 : null,
      );
    } catch (e) {
      if (session != _session) return;
      state = state.copyWith(loading: false, routingFailed: true);
      if (e is ApiException && _nonRetryableCodes.contains(e.code)) return;
      _failures++;
      _scheduleRetry(session);
    } finally {
      if (session == _session) _inFlight = false;
    }
  }

  void _scheduleRetry(int session) {
    _cancelRetry();
    _retryTimer = Timer(routingRetryDelay(_failures), () {
      _retryTimer = null;
      if (session == _session) unawaited(_requestRoute());
    });
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  /// Recenter button: follow the driver from now on.
  void follow() => state = state.copyWith(following: true);

  /// User panned/zoomed: stop stealing the camera.
  void stopFollowing() {
    if (state.following) state = state.copyWith(following: false);
  }

  @visibleForTesting
  bool get retryPending => _retryTimer != null;
}

final pickupNavigationProvider =
    NotifierProvider<PickupNavigationController, PickupNavigationState>(PickupNavigationController.new);
