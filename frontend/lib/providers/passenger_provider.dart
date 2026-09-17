import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/constants/app_strings.dart';
import '../core/errors/app_exception.dart';
import '../core/network/api_exception.dart';
import '../core/utils/nearby.dart';
import '../core/utils/validators.dart';
import '../models/enums.dart';
import '../models/profile.dart';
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
  bool get isAcknowledged =>
      myRequest != null && myRequest!.status == RequestStatus.acknowledged;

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

  /// Active drivers near the passenger.
  ///
  /// Once a driver has accepted, only that driver is shown: dispatch has
  /// already chosen who is coming, and leaving other vehicles on the map made
  /// it look as though any of them might be the one.
  List<Driver> get nearbyDrivers {
    final origin = mapOrigin;
    final acknowledgedBy = isAcknowledged ? myRequest!.acknowledgedBy : null;
    if (acknowledgedBy != null) {
      return drivers.where((d) => d.id == acknowledgedBy && d.latitude != null).toList();
    }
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

  @override
  PassengerSession build() {
    ref.onDispose(() {
      unawaited(_cleanup());
    });
    ref.listen<AsyncValue<RouteConfig?>>(routeConfigProvider, (_, next) {
      final route = next.valueOrNull;
      if (route != null) state = state.copyWith(route: route);
    });
    Future.microtask(_hydrate);
    return PassengerSession(route: ref.read(routeConfigProvider).valueOrNull);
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
    try {
      // Restore after an app restart: the active request may be in either
      // direction, so ask without one and adopt the request's direction.
      final existing = await ref.read(passengerRepositoryProvider).activeFor(
            passengerId: user.id,
            serviceId: service.id,
          );
      state = state.copyWith(
        myRequest: existing,
        direction: existing?.direction ?? state.direction,
        loading: false,
      );
      _listenDrivers(service.id);
      _listenMyRequest(user.id, service.id);
      unawaited(() async {
        final perm =
            await ref.read(locationServiceProvider).checkPermission();
        state = state.copyWith(permission: perm);
        if (perm == LocationPermissionUi.granted && !state.isWaiting) {
          await _ensureGpsWatch();
        }
      }());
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
    try {
      final loc = await location.getCurrent();
      state = state.copyWith(userLocation: loc, isLowAccuracy: location.isAccuracyPoor);
    } catch (_) {}
    if (_gpsSub != null) return;
    _gpsSub = location
        .watch(
          intervalSeconds: MapConstants.locationIntervalSeconds,
          distanceFilter: MapConstants.passengerMapDistanceFilterMeters,
        )
        .listen((p) {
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
    state = state.copyWith(busy: true);
    try {
      if (state.permission != LocationPermissionUi.granted) {
        await requestPermission();
      }
      if (state.permission != LocationPermissionUi.granted) {
        throw const AppException(ErrorMessages.location);
      }
      // A fresh fix at the moment of pressing: this exact point (no rounding,
      // no substitution) is what drivers see.
      final location = ref.read(locationServiceProvider);
      LatLngPoint loc;
      try {
        loc = await location.getCurrent();
      } on AppException {
        final last = state.userLocation;
        if (last == null) rethrow;
        loc = last;
      }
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
    }
  }

  Future<void> cancelWaiting() async {
    final req = state.myRequest;
    if (req == null || state.busy) return;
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
    }
    if (state.permission == LocationPermissionUi.granted) {
      await _ensureGpsWatch();
    }
  }

  Future<void> leaveScreen() => _cleanup();

  Future<void> _cleanup() async {
    final gps = _gpsSub;
    final drivers = _driverSub;
    final wait = _waitSub;
    _gpsSub = null;
    _driverSub = null;
    _waitSub = null;
    await gps?.cancel();
    await drivers?.cancel();
    await wait?.cancel();
    await ref.read(locationServiceProvider).stop();
    await ref.read(driverRepositoryProvider).disposeWatch();
    await ref.read(passengerRepositoryProvider).disposeWatch();
  }
}

final passengerControllerProvider =
    NotifierProvider<PassengerController, PassengerSession>(
  PassengerController.new,
);
