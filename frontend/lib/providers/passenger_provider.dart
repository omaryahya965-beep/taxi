import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/constants/app_strings.dart';
import '../core/errors/app_exception.dart';
import '../core/network/api_exception.dart';
import '../core/utils/dev_log.dart';
import '../core/utils/latency_trace.dart';
import '../core/utils/nearby.dart';
import '../core/utils/validators.dart';
import '../models/enums.dart';
import '../models/profile.dart';
import '../repositories/driver_repository.dart';
import '../repositories/passenger_repository.dart';
import '../services/location_service.dart';
import 'auth_provider.dart';
import 'device_location_provider.dart';
import 'service_provider.dart';

/// The in-progress "choose exactly where to be picked up" step, between
/// pressing "أنا هون" and confirming "تأكيد مكان الالتقاء". GPS only ever
/// *seeds* [selected]; once open, [selected] changes only through an explicit
/// tap/drag/reset, never from a background GPS update (see
/// [PassengerController._ensureGpsWatch], which only ever touches
/// [PassengerSession.userLocation]).
class PickupSelection {
  const PickupSelection({
    required this.selected,
    required this.gpsAvailable,
    this.gpsOrigin,
    this.outOfRange = false,
    this.busy = false,
  });

  /// Current pickup point -- always the last point accepted as inside the
  /// service area (or the initial seed, if the area is unknown/undefined).
  final LatLngPoint selected;

  /// Whether a real GPS fix was available to seed this selection. False only
  /// when permission was denied or the OS could not produce a fix at all.
  final bool gpsAvailable;

  /// The latest real GPS fix, if any -- what "استخدام موقعي الحالي" restores.
  final LatLngPoint? gpsOrigin;

  /// True right after a tap/drag was rejected for landing outside the
  /// service area; transient, cleared by the next accepted change.
  final bool outOfRange;

  /// Confirming ("تأكيد مكان الالتقاء") or re-fetching GPS is in flight.
  final bool busy;

  PickupSelection copyWith({
    LatLngPoint? selected,
    bool? gpsAvailable,
    LatLngPoint? gpsOrigin,
    bool? outOfRange,
    bool? busy,
  }) {
    return PickupSelection(
      selected: selected ?? this.selected,
      gpsAvailable: gpsAvailable ?? this.gpsAvailable,
      gpsOrigin: gpsOrigin ?? this.gpsOrigin,
      // Deliberately not `?? this.outOfRange`: every explicit update clears
      // the previous rejection unless the caller re-asserts it, so a stale
      // warning never survives past the change that fixed it.
      outOfRange: outOfRange ?? false,
      busy: busy ?? this.busy,
    );
  }
}

class PassengerSession {
  const PassengerSession({
    this.drivers = const [],
    this.myRequest,
    this.direction = Direction.aToB,
    this.userLocation,
    this.permission = LocationPermissionUi.unknown,
    this.loading = true,
    this.busy = false,
    this.error,
    this.reconnecting = false,
    this.offline = false,
    this.sessionExpired = false,
    this.isLowAccuracy = false,
    this.route,
    this.pickupSelection,
  });

  final List<Driver> drivers;
  final PassengerRequest? myRequest;
  final Direction direction;
  final LatLngPoint? userLocation;
  final LocationPermissionUi permission;
  final bool loading;

  /// "أنا هون" or cancel is in flight: buttons are disabled.
  final bool busy;
  final String? error;
  final bool reconnecting;
  final bool offline;
  final bool sessionExpired;
  final bool isLowAccuracy;

  /// The selected service's map configuration (center/bounds from the server).
  final RouteConfig? route;

  /// Non-null while the passenger is choosing/confirming their pickup point
  /// (step 2 of "أنا هون", before the request is created). See
  /// [PickupSelection].
  final PickupSelection? pickupSelection;

  bool get isWaiting => myRequest != null && myRequest!.isActive;

  /// Where "you are" on the map: live GPS when it is near the service,
  /// otherwise the service's own center (null before either is known).
  LatLngPoint? get mapOrigin {
    final loc = userLocation;
    final r = route;
    if (loc != null && (r == null || r.isNearService(loc.latitude, loc.longitude))) {
      return loc;
    }
    return r?.center;
  }

  /// Every active driver near the passenger -- a live presence map, not an
  /// assignment: no driver is ever singled out as "coming to you".
  List<Driver> get nearbyDrivers {
    final origin = mapOrigin;
    if (origin == null) {
      return drivers.where((d) => d.isActiveNow()).toList();
    }
    return NearbyFilter.activeDrivers(
      drivers: drivers,
      fromLat: origin.latitude,
      fromLng: origin.longitude,
      radiusMeters: 12000.0,
    ).map((e) => e.item).toList();
  }

  PassengerSession copyWith({
    List<Driver>? drivers,
    PassengerRequest? myRequest,
    bool clearRequest = false,
    Direction? direction,
    LatLngPoint? userLocation,
    LocationPermissionUi? permission,
    bool? loading,
    bool? busy,
    String? error,
    bool? reconnecting,
    bool? offline,
    bool? sessionExpired,
    bool? isLowAccuracy,
    RouteConfig? route,
    PickupSelection? pickupSelection,
    bool clearPickupSelection = false,
  }) {
    return PassengerSession(
      drivers: drivers ?? this.drivers,
      myRequest: clearRequest ? null : (myRequest ?? this.myRequest),
      direction: direction ?? this.direction,
      userLocation: userLocation ?? this.userLocation,
      permission: permission ?? this.permission,
      loading: loading ?? this.loading,
      busy: busy ?? this.busy,
      error: error,
      reconnecting: reconnecting ?? this.reconnecting,
      offline: offline ?? this.offline,
      sessionExpired: sessionExpired ?? this.sessionExpired,
      isLowAccuracy: isLowAccuracy ?? this.isLowAccuracy,
      route: route ?? this.route,
      pickupSelection: clearPickupSelection ? null : (pickupSelection ?? this.pickupSelection),
    );
  }
}

/// Overridable only for tests, so the WAITING heartbeat can be exercised on a
/// short real interval instead of waiting out the real
/// [MapConstants.passengerHeartbeatIntervalSeconds] (or fighting a fake-time
/// zone against streams/timers several layers deep in [DeviceLocationSession]).
/// Production code never overrides this.
final passengerHeartbeatIntervalProvider = Provider<Duration>(
  (ref) => const Duration(seconds: MapConstants.passengerHeartbeatIntervalSeconds),
);

class PassengerController extends Notifier<PassengerSession> {
  StreamSubscription<List<Driver>>? _driverSub;
  StreamSubscription<List<PassengerRequest>>? _waitSub;
  StreamSubscription<LatLngPoint>? _gpsSub;

  /// Liveness pulse while WAITING -- see [MapConstants.passengerHeartbeatIntervalSeconds]
  /// and PASSENGER_STALE_TIMEOUT_MINUTES server-side. Never runs unless
  /// [PassengerSession.isWaiting]; stopped the instant that stops being true,
  /// for any reason (confirm→cancel, expiry, route/role switch, disposal).
  Timer? _heartbeat;

  /// The physical fix is DEVICE state owned by [DeviceLocationSession]: a
  /// line change never clears it, so "أنا هون" reuses it (same 2-minute
  /// freshness rule) instead of waiting for a cold OS fix again.
  late final DeviceLocationSession _device;

  late final DriverRepository _driverRepo;
  late final PassengerRepository _passengerRepo;

  LatLngPoint? _freshFix() => _device.freshFix;

  @override
  PassengerSession build() {
    // Captured now: a ref cannot be read while/after disposal (see _cleanup).
    _device = ref.read(deviceLocationProvider);
    _driverRepo = ref.read(driverRepositoryProvider);
    _passengerRepo = ref.read(passengerRepositoryProvider);
    ref.onDispose(() {
      unawaited(_cleanup());
    });
    ref.listen<AsyncValue<RouteConfig?>>(routeConfigProvider, (_, next) {
      final route = next.valueOrNull;
      // While the config for a newly chosen line is still loading, the
      // provider still reports the previous line's value; adopting it would
      // put the old route, bubble and office marker back on the new map.
      if (route == null) return;
      if (route.id != ref.read(selectedServiceProvider)?.id) return;
      state = state.copyWith(route: route);
    });
    ref.listen<ServiceRoute?>(selectedServiceProvider, (previous, next) {
      if (previous?.id == next?.id) return;
      unawaited(_switchService());
    });
    Future.microtask(_hydrate);
    return PassengerSession(route: _configForSelected(), direction: _chosenDirection());
  }

  int _gen = 0;

  Direction _chosenDirection() =>
      ref.read(selectedServiceProvider.notifier).chosenDirection;

  /// Only ever the selected line's own config -- see the listener above.
  RouteConfig? _configForSelected() {
    final config = ref.read(routeConfigProvider).valueOrNull;
    if (config == null) return null;
    return config.id == ref.read(selectedServiceProvider)?.id ? config : null;
  }

  /// Leave the previous line completely before joining the new one: the
  /// realtime partition is unsubscribed, and drivers, "my request" and the
  /// static geometry (route line, bubble, mask, office marker, bounds) are
  /// all dropped rather than carried across, so nothing from the old line can
  /// survive on the new map. An active waiting presence (or an in-progress,
  /// unconfirmed pickup selection) on the OLD line is never left behind
  /// either: it is cancelled on the backend immediately, with no grace
  /// period -- a waiting passenger must never accidentally remain visible on
  /// a line they are no longer on.
  Future<void> _switchService() async {
    final gen = ++_gen;
    await _cancelActiveRequestSilently();
    await _cleanup();
    if (gen != _gen) return;
    // Only service state is reset; the physical fix and permission carry over.
    devLog('[GPS-LIFECYCLE] fix-preserved (passenger service switch)');
    state = PassengerSession(
      route: _configForSelected(),
      direction: _chosenDirection(),
      userLocation: state.userLocation,
      isLowAccuracy: state.isLowAccuracy,
      permission: state.permission,
    );
    if (ref.read(selectedServiceProvider) == null) return;
    await _hydrate();
  }

  Future<void> _hydrate() async {
    final user = ref.read(sessionProvider).user;
    final service = ref.read(selectedServiceProvider);
    if (user == null || service == null) {
      state = state.copyWith(
        loading: false,
        sessionExpired: true,
        error: ErrorMessages.session,
      );
      return;
    }
    // The map itself (tiles, static geometry, pan/zoom) never waits on any of
    // this -- it renders from the very first frame regardless. This just
    // starts every independent startup task (driver fleet, "my request"
    // realtime channel, GPS permission/fix) concurrently rather than
    // serially, so a driver marker or the first GPS fix is never delayed
    // behind an unrelated REST round-trip. See docs/MAPS_AND_GEO.md
    // "Mobile startup".
    devLog('[GPS-STARTUP] hydrate started at ${DateTime.now().toIso8601String()}');
    final startupDirection = state.direction;
    _listenDrivers(service.id);
    _listenMyRequest(user.id, service.id);
    unawaited(() async {
      final perm = await ref.read(locationServiceProvider).checkPermission();
      devLog('[GPS-STARTUP] permission=$perm at ${DateTime.now().toIso8601String()}');
      state = state.copyWith(permission: perm);
      if (perm == LocationPermissionUi.granted && !state.isWaiting) {
        await _ensureGpsWatch();
      }
    }());
    try {
      // Restore after an app restart: the active request may be in either
      // direction, so ask without one and adopt the request's direction.
      final existing = await ref.read(passengerRepositoryProvider).activeFor(
            passengerId: user.id,
            serviceId: service.id,
          );
      final restoredDirection = existing?.direction;
      state = state.copyWith(
        myRequest: existing,
        direction: restoredDirection ?? state.direction,
        loading: false,
      );
      // The concurrent listeners above started on `startupDirection` for a
      // fast first frame; only resubscribe if the restored request turned
      // out to be in the other direction.
      if (restoredDirection != null && restoredDirection != startupDirection) {
        _listenDrivers(service.id);
        _listenMyRequest(user.id, service.id);
      }
      if (existing != null && existing.isActive) {
        // Server state wins over local/cached state on refresh/reopen: an
        // already-active presence resumes its heartbeat immediately (so it
        // never lapses just because the app briefly reloaded) and never
        // carries a live GPS watch, regardless of what the concurrent
        // permission check above decided before this restore was known.
        await _stopGps(reason: 'restored-waiting');
        _ensureHeartbeat();
      }
    } catch (e) {
      state = state.copyWith(
        loading: false,
        offline: true,
        error: e is AppException ? e.message : ErrorMessages.network,
      );
    }
  }

  void setDirection(Direction dir) {
    if (state.direction == dir) return;
    state = state.copyWith(direction: dir, clearRequest: true);
    final user = ref.read(sessionProvider).user;
    final service = ref.read(selectedServiceProvider);
    if (user != null && service != null) {
      // Drivers and "my request" are both scoped to the chosen direction; the
      // new watches replace (and unsubscribe) the previous ones and load a
      // fresh snapshot for the new direction.
      _listenDrivers(service.id);
      _listenMyRequest(user.id, service.id);
    }
  }

  void _onStreamError(Object e) {
    final code = e is AppException ? e.code : null;
    final expired = code == AppErrorCodes.sessionExpired;
    state = state.copyWith(
      reconnecting: code == AppErrorCodes.reconnecting,
      sessionExpired: expired,
      offline: !expired,
      error: e is AppException ? e.message : ErrorMessages.network,
    );
  }

  void _listenDrivers(String serviceId) {
    unawaited(_driverSub?.cancel());
    _driverSub = ref
        .read(driverRepositoryProvider)
        .watchActiveForService(serviceId, direction: state.direction)
        .listen(
      (list) {
        state = state.copyWith(
          drivers: list,
          reconnecting: false,
          offline: false,
          error: null,
        );
      },
      onError: _onStreamError,
    );
  }

  void _listenMyRequest(String passengerId, String serviceId) {
    unawaited(_waitSub?.cancel());
    _waitSub = ref
        .read(passengerRepositoryProvider)
        .watchWaiting(serviceId, direction: state.direction)
        .listen(
      (list) {
        for (final r in list) {
          if (r.passengerId == passengerId &&
              r.isActive &&
              (r.direction == null || r.direction == state.direction)) {
            state = state.copyWith(myRequest: r);
            return;
          }
        }
        if (state.myRequest != null &&
            !list.any((r) => r.id == state.myRequest!.id && r.isActive)) {
          state = state.copyWith(clearRequest: true);
          _stopHeartbeat();
          // Request finished (picked up / expired): resume live location.
          if (state.permission == LocationPermissionUi.granted) {
            unawaited(_ensureGpsWatch());
          }
        }
      },
      onError: _onStreamError,
    );
  }

  Future<LocationPermissionUi> requestPermission() async {
    final perm =
        await ref.read(locationServiceProvider).requestPermission();
    state = state.copyWith(permission: perm);
    if (perm == LocationPermissionUi.granted) {
      await _ensureGpsWatch();
    }
    return perm;
  }

  Future<void> _ensureGpsWatch() async {
    _device.ensureWatch(
      intervalSeconds: MapConstants.locationIntervalSeconds,
      distanceFilter: MapConstants.passengerMapDistanceFilterMeters,
    );
    _gpsSub ??= _device.fixes.listen((p) {
      state = state.copyWith(userLocation: p, isLowAccuracy: _device.service.isAccuracyPoor);
    });
    final existing = _device.freshFix;
    if (existing != null && state.userLocation == null) {
      state = state.copyWith(userLocation: existing, isLowAccuracy: _device.service.isAccuracyPoor);
    }
    devLog('[GPS-STARTUP] preparing fix at ${DateTime.now().toIso8601String()}');
    // Last-known (within the freshness window) + one fresh fix, in the
    // background; both arrive through the fixes stream above.
    unawaited(_device.prepare());
  }

  /// Full stop, not just detach: cancels this controller's own listener AND
  /// tells the shared device session to stop the underlying OS stream. A
  /// "meet me here" pickup marker is never a continuous-tracking feature, so
  /// this runs the instant one isn't legitimately needed any more (confirmed
  /// presence, route/role switch, disposal) -- see docs/MAPS_AND_GEO.md
  /// "Passenger pickup-location selection".
  Future<void> _stopGps({String reason = ''}) async {
    await _gpsSub?.cancel();
    _gpsSub = null;
    await _device.stopWatch(reason: reason);
  }

  /// Starts (or restarts) the WAITING liveness pulse. Idempotent: safe to
  /// call repeatedly (e.g. from both a fresh confirm and a restored-on-
  /// refresh request) without ever running two timers at once.
  void _ensureHeartbeat() {
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(
      ref.read(passengerHeartbeatIntervalProvider),
      (_) => unawaited(_sendHeartbeat()),
    );
  }

  void _stopHeartbeat() {
    _heartbeat?.cancel();
    _heartbeat = null;
  }

  Future<void> _sendHeartbeat() async {
    final req = state.myRequest;
    if (req == null || !req.isActive) {
      _stopHeartbeat();
      return;
    }
    try {
      await ref.read(passengerRepositoryProvider).heartbeat(req.id);
    } on ApiException catch (e) {
      if (e.code == 'request_expired' || e.code == 'request_not_found' || e.code == 'invalid_transition') {
        // The backend is authoritative: the grace period already elapsed (or
        // the request ended some other way) before this heartbeat landed.
        // The realtime channel normally clears this already; react here too
        // in case that event hasn't arrived yet (e.g. a WebSocket hiccup).
        _stopHeartbeat();
        if (state.myRequest?.id == req.id) {
          state = state.copyWith(clearRequest: true);
          if (state.permission == LocationPermissionUi.granted) {
            unawaited(_ensureGpsWatch());
          }
        }
      }
      // Any other failure (network blip, 5xx): stay silent and try again on
      // the next tick -- a handful of missed heartbeats is exactly what the
      // server-side grace period exists to absorb.
    } catch (_) {
      // Offline/timeout: same tolerance as above.
    }
  }

  /// Best-effort, immediate cancel used only when the passenger is leaving
  /// the passenger flow entirely (route switch, role switch) -- unlike
  /// [cancelWaiting] this never resumes GPS afterward; the caller decides
  /// what happens next. A failure here is not fatal: the server-side grace
  /// period is the backstop if this particular call could not get through.
  Future<void> _cancelActiveRequestSilently() async {
    _stopHeartbeat();
    final req = state.myRequest;
    if (req == null) return;
    try {
      await ref.read(passengerRepositoryProvider).cancel(req.id);
    } on ApiException catch (_) {
      // Already gone (expired/cancelled/not found) or a transient failure:
      // either way we are leaving regardless, so nothing more to do here.
    } catch (_) {
      // Offline: same as above.
    }
  }

  /// Step 1 of "أنا هون": get a starting point (GPS when available) and open
  /// pickup selection -- the passenger is NOT registered as waiting yet. A
  /// no-op while already waiting, already selecting, or another call is in
  /// flight (idempotent against duplicate taps, same as the old one-step
  /// flow was).
  Future<void> beginPickupSelection() async {
    if (state.busy || state.pickupSelection != null || state.isWaiting) return;
    final user = ref.read(sessionProvider).user;
    final service = ref.read(selectedServiceProvider);
    if (user == null || service == null) {
      throw const AppException(ErrorMessages.unauthorized);
    }
    state = state.copyWith(busy: true);
    try {
      if (state.permission != LocationPermissionUi.granted) {
        await requestPermission();
      }
      // GPS is best-effort here: permission denied or an unavailable fix
      // must not block manual selection (see AGENTS.md-adjacent requirement
      // "do not fully block the user"). Only a genuinely missing fallback
      // (no fix AND no route geometry yet) fails outright, same as the old
      // flow did when it had nothing to submit at all.
      LatLngPoint? gps;
      if (state.permission == LocationPermissionUi.granted) {
        final reused = _freshFix();
        if (reused != null) {
          gps = reused;
        } else {
          try {
            gps = await _device.acquire();
          } on AppException {
            gps = state.userLocation;
          }
        }
      }
      if (gps != null && !Validators.isValidLatLng(gps.latitude, gps.longitude)) {
        gps = null;
      }
      final initial = gps ?? state.route?.center;
      if (initial == null) {
        throw const AppException(ErrorMessages.location);
      }
      state = state.copyWith(
        userLocation: gps ?? state.userLocation,
        pickupSelection: PickupSelection(
          selected: initial,
          gpsAvailable: gps != null,
          gpsOrigin: gps,
        ),
      );
    } finally {
      if (state.busy) state = state.copyWith(busy: false);
    }
  }

  /// Passenger tapped the map or dragged the pickup marker to [point].
  /// Validated against the same service-area polygon the server enforces
  /// (`RouteConfig.containsPoint`, generated from the identical persisted
  /// geometry -- see AGENTS.md "one geometry source of truth"): a point
  /// outside it is rejected client-side, the marker keeps its last accepted
  /// position, and [PickupSelection.outOfRange] flags the message to show.
  /// The server independently re-validates on confirm regardless.
  void updatePickupSelection(LatLngPoint point) {
    final sel = state.pickupSelection;
    if (sel == null) return;
    if (!Validators.isValidLatLng(point.latitude, point.longitude)) return;
    final route = state.route;
    if (route != null && !route.containsPoint(point.latitude, point.longitude)) {
      state = state.copyWith(pickupSelection: sel.copyWith(outOfRange: true));
      return;
    }
    state = state.copyWith(pickupSelection: sel.copyWith(selected: point));
  }

  /// "استخدام موقعي الحالي": snaps the pickup marker back to a fresh GPS fix,
  /// discarding any manual adjustment.
  Future<void> resetPickupToGps() async {
    final sel = state.pickupSelection;
    if (sel == null || sel.busy) return;
    state = state.copyWith(pickupSelection: sel.copyWith(busy: true));
    try {
      if (state.permission != LocationPermissionUi.granted) {
        await requestPermission();
      }
      LatLngPoint? gps = state.permission == LocationPermissionUi.granted ? _freshFix() : null;
      if (gps == null && state.permission == LocationPermissionUi.granted) {
        try {
          gps = await _device.acquire();
        } on AppException {
          gps = null;
        }
      }
      if (gps == null || !Validators.isValidLatLng(gps.latitude, gps.longitude)) {
        state = state.copyWith(
          pickupSelection: state.pickupSelection?.copyWith(busy: false),
          error: ErrorMessages.location,
        );
        return;
      }
      state = state.copyWith(
        userLocation: gps,
        pickupSelection: PickupSelection(selected: gps, gpsAvailable: true, gpsOrigin: gps),
      );
    } finally {
      if (state.pickupSelection?.busy == true) {
        state = state.copyWith(pickupSelection: state.pickupSelection?.copyWith(busy: false));
      }
    }
  }

  /// Closes pickup selection without registering any presence.
  void cancelPickupSelection() {
    if (state.pickupSelection == null) return;
    state = state.copyWith(clearPickupSelection: true);
  }

  /// Step 2 of "أنا هون": submit the CONFIRMED pickup point (the selected
  /// marker position, not necessarily the raw GPS fix) to the server, which
  /// independently re-validates it. Only now does the passenger become
  /// visible to drivers.
  Future<void> confirmPickup() async {
    final sel = state.pickupSelection;
    if (sel == null || state.busy) return;
    final user = ref.read(sessionProvider).user;
    final service = ref.read(selectedServiceProvider);
    if (user == null || service == null) {
      throw const AppException(ErrorMessages.unauthorized);
    }
    final route = state.route;
    if (route != null && !route.containsPoint(sel.selected.latitude, sel.selected.longitude)) {
      // Defense in depth only (e.g. route config changed mid-selection): the
      // UI already disables confirming while out of range.
      state = state.copyWith(pickupSelection: sel.copyWith(outOfRange: true));
      throw const AppException(ErrorMessages.outsideServiceArea);
    }
    LatencyTrace.begin('wait_here');
    state = state.copyWith(busy: true, pickupSelection: sel.copyWith(busy: true));
    try {
      // The server is the final authority regardless of the client-side
      // check above (see Errors.outside_service_area / outside_corridor).
      final req = await ref.read(passengerRepositoryProvider).waitHere(
            passengerId: user.id,
            serviceId: service.id,
            latitude: sel.selected.latitude,
            longitude: sel.selected.longitude,
            direction: state.direction,
          );
      state = state.copyWith(myRequest: req, busy: false, clearPickupSelection: true);
      // "Meet me here", not continuous tracking: no GPS watch while waiting,
      // and the confirmed point survives entirely on the heartbeat below --
      // never on a background location update.
      await _stopGps(reason: 'passenger-waiting');
      _ensureHeartbeat();
    } catch (e) {
      // The server independently re-validated and rejected the point (stale
      // client polygon, area flipped mid-session, tampered request, ...):
      // reflect that on the marker too, not just the error toast.
      final code = e is ApiException ? e.code : null;
      final rejectedByServer = code == 'outside_service_area' || code == 'outside_corridor';
      if (rejectedByServer) {
        state = state.copyWith(pickupSelection: state.pickupSelection?.copyWith(outOfRange: true));
      }
      rethrow;
    } finally {
      if (state.busy) {
        // Preserve whatever the catch block above just set: copyWith's
        // outOfRange defaults to clearing unless re-asserted here.
        final current = state.pickupSelection;
        state = state.copyWith(
          busy: false,
          pickupSelection: current?.copyWith(busy: false, outOfRange: current.outOfRange),
        );
      }
      LatencyTrace.end();
    }
  }

  Future<void> cancelWaiting() async {
    final req = state.myRequest;
    if (req == null || state.busy) return;
    LatencyTrace.begin('cancel');
    state = state.copyWith(busy: true);
    try {
      // Server first: if the cancel fails the request is still active and the
      // UI keeps showing it. The server broadcasts the removal to drivers.
      try {
        await ref.read(passengerRepositoryProvider).cancel(req.id);
      } on ApiException catch (e) {
        // Already finished on the server (expired / picked up): nothing to keep.
        if (e.code != 'request_expired' && e.code != 'invalid_transition' && e.code != 'request_not_found') {
          rethrow;
        }
      }
      if (state.myRequest?.id == req.id) {
        state = state.copyWith(clearRequest: true, busy: false);
        _stopHeartbeat();
      }
    } finally {
      if (state.busy) state = state.copyWith(busy: false);
      LatencyTrace.end();
    }
    if (state.permission == LocationPermissionUi.granted) {
      await _ensureGpsWatch();
    }
  }

  Future<void> leaveScreen() => _cleanup();

  /// Passenger -> Driver (or any other full exit from the passenger role):
  /// cancel an active waiting request immediately (no grace period), discard
  /// an in-progress pickup selection, and fully release every passenger-side
  /// resource (GPS, heartbeat, realtime subscriptions) -- called by the role
  /// switch *before* navigating away, so a single session can never appear
  /// as an active passenger while also operating as a driver. Idempotent and
  /// safe even with nothing active.
  Future<void> leaveForOtherRole() async {
    await _cancelActiveRequestSilently();
    await _cleanup();
    state = state.copyWith(clearRequest: true, clearPickupSelection: true, busy: false);
  }

  /// Full resource teardown: realtime subscriptions AND the GPS watch AND
  /// the heartbeat timer. Never touches the backend request itself (that is
  /// only ever cancelled from an explicit action -- see
  /// [_cancelActiveRequestSilently] / [cancelWaiting] -- so an incidental
  /// disposal, e.g. a stray rebuild, can never silently cancel a legitimate
  /// waiting presence; only leaving the passenger role/line does, and those
  /// call sites cancel the backend request themselves before this runs).
  Future<void> _cleanup() async {
    final drivers = _driverRepo;
    final passengers = _passengerRepo;
    final driverSub = _driverSub;
    final wait = _waitSub;
    _driverSub = null;
    _waitSub = null;
    _stopHeartbeat();
    await _stopGps(reason: 'passenger-cleanup');
    await driverSub?.cancel();
    await wait?.cancel();
    await drivers.disposeWatch();
    await passengers.disposeWatch();
  }
}

final passengerControllerProvider =
    NotifierProvider<PassengerController, PassengerSession>(
  PassengerController.new,
);
