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
import 'service_provider.dart';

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
    );
  }
}

class PassengerController extends Notifier<PassengerSession> {
  StreamSubscription<List<Driver>>? _driverSub;
  StreamSubscription<List<PassengerRequest>>? _waitSub;
  StreamSubscription<LatLngPoint>? _gpsSub;

  /// When `state.userLocation` was last set from a real fix. "أنا هون" reuses
  /// it (same 2-minute freshness rule as LocationService's last-known
  /// position) instead of waiting 1-2 s for a brand-new OS fix per tap.
  DateTime? _fixAt;
  static const _maxFixAge = Duration(minutes: 2);

  late final LocationService _location;
  late final DriverRepository _driverRepo;
  late final PassengerRepository _passengerRepo;

  LatLngPoint? _freshFix() {
    final at = _fixAt;
    final loc = state.userLocation;
    if (loc == null || at == null) return null;
    return DateTime.now().difference(at) <= _maxFixAge ? loc : null;
  }

  @override
  PassengerSession build() {
    // Captured now: a ref cannot be read while/after disposal (see _cleanup).
    _location = ref.read(locationServiceProvider);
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
  /// survive on the new map.
  Future<void> _switchService() async {
    await _cleanup();
    state = PassengerSession(
      route: _configForSelected(),
      direction: _chosenDirection(),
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
    if (_gpsSub != null) return;
    final location = ref.read(locationServiceProvider);
    devLog('[GPS-STARTUP] requesting first fix at ${DateTime.now().toIso8601String()}');
    try {
      final loc = await location.getCurrent();
      devLog('[GPS-STARTUP] first fix received at ${DateTime.now().toIso8601String()} '
          '(${loc.latitude}, ${loc.longitude})');
      _fixAt = DateTime.now();
      state = state.copyWith(userLocation: loc, isLowAccuracy: location.isAccuracyPoor);
    } catch (e) {
      devLog('[GPS-STARTUP] first fix failed at ${DateTime.now().toIso8601String()}: $e');
    }
    if (_gpsSub != null) return;
    _gpsSub = location
        .watch(
          intervalSeconds: MapConstants.locationIntervalSeconds,
          distanceFilter: MapConstants.passengerMapDistanceFilterMeters,
        )
        .listen((p) {
      _fixAt = DateTime.now();
      state = state.copyWith(userLocation: p, isLowAccuracy: location.isAccuracyPoor);
    });
  }

  /// "أنا هون": idempotent on the server; ignored while a call is in flight.
  Future<void> waitHere() async {
    if (state.busy) return;
    final user = ref.read(sessionProvider).user;
    final service = ref.read(selectedServiceProvider);
    if (user == null || service == null) {
      throw const AppException(ErrorMessages.unauthorized);
    }
    LatencyTrace.begin('wait_here');
    state = state.copyWith(busy: true);
    try {
      if (state.permission != LocationPermissionUi.granted) {
        await requestPermission();
      }
      if (state.permission != LocationPermissionUi.granted) {
        throw const AppException(ErrorMessages.location);
      }
      // The latest fix from the running GPS stream when it is still fresh
      // (this exact point, no rounding or substitution, is what drivers
      // see); otherwise wait for a real one. Never a fake/default point.
      final location = ref.read(locationServiceProvider);
      final reused = _freshFix();
      LatLngPoint loc;
      if (reused != null) {
        loc = reused;
      } else {
        try {
          loc = await location.getCurrent();
        } on AppException {
          final last = state.userLocation;
          if (last == null) rethrow;
          loc = last;
        }
      }
      LatencyTrace.mark(reused != null ? 'gps-reused' : 'gps-acquired');
      if (!Validators.isValidLatLng(loc.latitude, loc.longitude)) {
        throw const AppException(ErrorMessages.invalidCoordinates);
      }
      // No optimistic request: "waiting" shows only once the server stored it.
      final req = await ref.read(passengerRepositoryProvider).waitHere(
            passengerId: user.id,
            serviceId: service.id,
            latitude: loc.latitude,
            longitude: loc.longitude,
            direction: state.direction,
          );
      state = state.copyWith(myRequest: req, userLocation: loc, busy: false);
      // Battery: no continuous tracking while standing and waiting.
      await _gpsSub?.cancel();
      _gpsSub = null;
      await location.stop();
    } finally {
      if (state.busy) state = state.copyWith(busy: false);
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

  Future<void> _cleanup() async {
    final location = _location;
    final drivers = _driverRepo;
    final passengers = _passengerRepo;
    final gps = _gpsSub;
    final driverSub = _driverSub;
    final wait = _waitSub;
    _gpsSub = null;
    _driverSub = null;
    _waitSub = null;
    await gps?.cancel();
    await driverSub?.cancel();
    await wait?.cancel();
    await location.stop();
    await drivers.disposeWatch();
    await passengers.disposeWatch();
  }
}

final passengerControllerProvider =
    NotifierProvider<PassengerController, PassengerSession>(
  PassengerController.new,
);
