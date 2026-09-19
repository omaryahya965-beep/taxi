import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/constants/app_strings.dart';
import '../core/errors/app_exception.dart';
import '../core/utils/dev_log.dart';
import '../core/utils/gps_write_gate.dart';
import '../core/utils/latency_trace.dart';
import '../core/utils/navigation_geo.dart';
import '../core/utils/validators.dart';
import '../models/enums.dart';
import '../models/profile.dart';
import '../repositories/passenger_repository.dart';
import '../services/dev/dev_location_override.dart';
import '../services/location_service.dart';
import 'auth_provider.dart';
import 'service_provider.dart';

/// Driver session state: presence-only live map. The driver sees every
/// active passenger in their own partition; there is no assignment, offer,
/// or pickup concept -- that was an earlier dispatch subsystem, since
/// removed entirely.
class DriverSession {
  const DriverSession({
    this.driver,
    this.direction = Direction.aToB,
    this.waiting = const [],
    this.liveGps,
    this.heading,
    this.tracking = false,
    this.loading = false,
    this.error,
    this.reconnecting = false,
    this.offline = false,
    this.sessionExpired = false,
    this.permission = LocationPermissionUi.unknown,
  });

  final Driver? driver;
  final Direction direction;

  /// Every active passenger presence in this driver's partition (same
  /// service/direction, inside the service area) -- comes from the realtime
  /// keyed store (snapshot + deltas), so the count and the map markers can
  /// never disagree.
  final List<PassengerRequest> waiting;

  final LatLngPoint? liveGps;

  /// Direction of travel for the vehicle marker (degrees from north).
  final double? heading;
  final bool tracking;

  /// Start/end service in flight.
  final bool loading;
  final String? error;
  final bool reconnecting;
  final bool offline;
  final bool sessionExpired;
  final LocationPermissionUi permission;

  DriverSession copyWith({
    Driver? driver,
    Direction? direction,
    List<PassengerRequest>? waiting,
    LatLngPoint? liveGps,
    double? heading,
    bool? tracking,
    bool? loading,
    String? error,
    bool? reconnecting,
    bool? offline,
    bool? sessionExpired,
    LocationPermissionUi? permission,
  }) {
    return DriverSession(
      driver: driver ?? this.driver,
      direction: direction ?? this.direction,
      waiting: waiting ?? this.waiting,
      liveGps: liveGps ?? this.liveGps,
      heading: heading ?? this.heading,
      tracking: tracking ?? this.tracking,
      loading: loading ?? this.loading,
      error: error,
      reconnecting: reconnecting ?? this.reconnecting,
      offline: offline ?? this.offline,
      sessionExpired: sessionExpired ?? this.sessionExpired,
      permission: permission ?? this.permission,
    );
  }
}

class DriverController extends Notifier<DriverSession> {
  StreamSubscription<List<PassengerRequest>>? _waitSub;
  StreamSubscription<LatLngPoint>? _gpsSub;
  Timer? _heartbeat;
  final _gate = GpsWriteGate();
  bool _writing = false;
  bool _seatsWriting = false;
  LatLngPoint? _lastPoint;

  /// Latest fix seen from the continuous GPS stream and when. "ابدأ السيرفس"
  /// reuses it instead of asking the OS for a brand-new fix on every tap (which
  /// takes 1-2 s on a phone). Same freshness rule as LocationService's
  /// last-known-position (2 minutes); older than that -> a real fix is awaited.
  LatLngPoint? _fix;
  DateTime? _fixAt;
  static const _maxFixAge = Duration(minutes: 2);

  /// Set from the moment "إنهاء السيرفس" is tapped until it resolves, so no
  /// heartbeat/location write can race the end request.
  bool _ending = false;

  late final PassengerRepository _passengers;
  late final LocationService _location;

  void _rememberFix(LatLngPoint point) {
    _fix = point;
    _fixAt = DateTime.now();
  }

  LatLngPoint? _freshFix() {
    final at = _fixAt;
    if (_fix == null || at == null) return null;
    return DateTime.now().difference(at) <= _maxFixAge ? _fix : null;
  }

  @override
  DriverSession build() {
    // Captured now: a ref cannot be read while/after the provider is disposed,
    // and _cleanup (also run from onDispose) needs both.
    _passengers = ref.read(passengerRepositoryProvider);
    _location = ref.read(locationServiceProvider);
    ref.onDispose(() {
      unawaited(_cleanup());
    });
    ref.listen<ServiceRoute?>(selectedServiceProvider, (previous, next) {
      if (previous?.id == next?.id) return;
      unawaited(_switchService());
    });
    Future.microtask(_hydrate);
    return DriverSession(loading: false, direction: _chosenDirection());
  }

  Direction _chosenDirection() =>
      ref.read(selectedServiceProvider.notifier).chosenDirection;

  /// Leave the previous line completely before joining the new one: the
  /// passenger partition is unsubscribed, GPS writing stops, and the driver
  /// record plus the waiting list are dropped rather than carried across. The
  /// UI only allows this while off shift (and the server refuses a second
  /// shift anyway -- see drivers/shift.py), so no live shift is abandoned.
  Future<void> _switchService() async {
    await _cleanup();
    state = DriverSession(loading: false, direction: _chosenDirection());
    if (ref.read(selectedServiceProvider) == null) return;
    await _hydrate();
  }

  Future<void> _hydrate() async {
    final user = ref.read(sessionProvider).user;
    final service = ref.read(selectedServiceProvider);
    if (user == null || service == null) {
      state = const DriverSession(
        loading: false,
        sessionExpired: true,
        error: ErrorMessages.session,
      );
      return;
    }
    // [DEV-GPS] identity + which location source this session resolved to.
    logDevLocationOverrideStatus(driverEmail: user.email);
    try {
      final driver = await ref.read(driverRepositoryProvider).getByUserAndService(
            userId: user.id,
            serviceId: service.id,
          );
      final isAlreadyActive =
          driver != null && driver.status != DriverStatus.offline;
      state = DriverSession(
        driver: driver,
        // On shift, the server's stored direction is the one the driver is
        // actually live in; off shift it is only a leftover, so the direction
        // chosen with the line wins.
        direction:
            (isAlreadyActive ? driver.direction : null) ?? _chosenDirection(),
        tracking: isAlreadyActive,
        loading: false,
      );
      _listenWaiting(service.id);
      final perm = await ref.read(locationServiceProvider).checkPermission();
      state = state.copyWith(permission: perm);
      if (perm == LocationPermissionUi.granted) {
        await _ensureGpsWatch();
        unawaited(_seedFirstFix());
        if (isAlreadyActive) _ensureHeartbeat();
      }
    } catch (e) {
      state = DriverSession(
        loading: false,
        error: e is AppException ? e.message : ErrorMessages.network,
        offline: true,
      );
    }
  }

  void _listenWaiting(String serviceId) {
    unawaited(_waitSub?.cancel());
    _waitSub = ref
        .read(passengerRepositoryProvider)
        .watchWaiting(serviceId, direction: state.direction)
        .listen(
      (list) {
        state = state.copyWith(
          waiting: [for (final r in list) if (r.status == RequestStatus.waiting && r.isActive) r],
          reconnecting: false,
          offline: false,
          error: null,
        );
      },
      onError: (Object e) {
        final code = e is AppException ? e.code : null;
        final expired = code == AppErrorCodes.sessionExpired;
        state = state.copyWith(
          reconnecting: code == AppErrorCodes.reconnecting,
          sessionExpired: expired,
          offline: !expired,
          error: e is AppException ? e.message : ErrorMessages.network,
        );
      },
    );
  }

  Future<void> setup({
    required String vehicleNumber,
    required int seats,
  }) async {
    final user = ref.read(sessionProvider).user;
    final service = ref.read(selectedServiceProvider);
    if (user == null || service == null) {
      throw const AppException(ErrorMessages.session);
    }
    final driver = await ref.read(driverRepositoryProvider).upsertSetup(
          userId: user.id,
          serviceId: service.id,
          vehicleNumber: vehicleNumber,
          seats: seats,
        );
    state = state.copyWith(driver: driver, loading: false);
    _listenWaiting(driver.serviceId);
  }

  Future<LocationPermissionUi> ensureLocation() async {
    final perm = await ref.read(locationServiceProvider).requestPermission();
    state = state.copyWith(permission: perm);
    if (perm == LocationPermissionUi.granted) {
      await _ensureGpsWatch();
    }
    return perm;
  }

  Future<void> setDirection(Direction direction) async {
    if (state.direction == direction || state.loading) return;
    state = state.copyWith(direction: direction);
    final driver = state.driver;
    if (driver == null) return;
    final updated = await ref
        .read(driverRepositoryProvider)
        .updateDirection(driverId: driver.id, direction: direction);
    state = state.copyWith(driver: updated);
    if (state.tracking) {
      // New partition: drop the old list and resubscribe (snapshot + deltas).
      state = state.copyWith(waiting: const []);
      _listenWaiting(updated.serviceId);
    }
  }

  Future<void> startService({Direction? direction}) async {
    if (state.loading) return;
    final driver = state.driver;
    if (driver == null || driver.vehicleNumber.isEmpty) {
      throw const AppException(ErrorMessages.vehicleRequired);
    }
    LatencyTrace.begin('start_service');
    state = state.copyWith(loading: true, error: null);
    try {
      final targetDirection = direction ?? state.direction;
      if (state.permission != LocationPermissionUi.granted) {
        final perm = await ensureLocation();
        if (perm != LocationPermissionUi.granted) {
          throw const AppException(ErrorMessages.location);
        }
      }
      // Latest fresh fix from the running GPS stream; only when there is none
      // (never had one / older than the freshness window) wait for a real fix.
      // No fake or default coordinate is ever substituted.
      final reused = _freshFix();
      final point = reused ?? await ref.read(locationServiceProvider).getCurrent();
      _rememberFix(point);
      _lastPoint = point;
      LatencyTrace.mark(reused != null ? 'gps-reused' : 'gps-acquired');
      // [DEV-GPS] the single most decision-critical write: this is the exact
      // coordinate that will make this browser's driver appear somewhere on
      // every passenger's map. Printed unconditionally (devLog compiles out
      // of release) so two dev sessions being compared side by side never
      // have to go hunting for it.
      devLog('[DEV-GPS] POST driver/location lat=${point.latitude} lng=${point.longitude}');
      final started = await ref.read(driverRepositoryProvider).startService(
            driver: driver,
            latitude: point.latitude,
            longitude: point.longitude,
            direction: targetDirection,
          );
      _gate.markWritten(latitude: point.latitude, longitude: point.longitude, now: DateTime.now().toUtc());
      state = state.copyWith(
        driver: started,
        direction: targetDirection,
        tracking: true,
        loading: false,
        error: null,
        liveGps: point,
      );
      // On shift now: the server grants the partition's passenger events.
      _listenWaiting(started.serviceId);
      await _ensureGpsWatch();
      _ensureHeartbeat();
    } catch (e) {
      state = state.copyWith(
        loading: false,
        error: e is AppException ? e.message : 'تعذر بدء الخدمة. يرجى المحاولة ثانية',
      );
      rethrow;
    } finally {
      LatencyTrace.end();
    }
  }

  /// Ask for one fix as soon as the dashboard opens (the stream alone may not
  /// emit until the driver moves), so a fresh fix normally already exists by
  /// the time "ابدأ السيرفس" is pressed. One request, no extra polling.
  Future<void> _seedFirstFix() async {
    if (_freshFix() != null) return;
    try {
      final p = await ref.read(locationServiceProvider).getCurrent();
      if (_fix == null) _rememberFix(p);
    } catch (_) {
      // No fix yet: startService will wait for a real one, never fake one.
    }
  }

  Future<void> _ensureGpsWatch() async {
    if (_gpsSub != null) return;
    final location = ref.read(locationServiceProvider);
    // [DEV-GPS] diagnostics, remove with the dev location override.
    devLog('[DEV-GPS] watch source = ${location.runtimeType}');
    _gpsSub = location
        .watch(
          intervalSeconds: MapConstants.locationIntervalSeconds,
          distanceFilter: MapConstants.locationDistanceFilterMeters,
        )
        .listen(
      (point) {
        final heading = _headingFor(point);
        _lastPoint = point;
        _rememberFix(point);
        state = state.copyWith(liveGps: point, heading: heading);
        // [DEV-GPS] what the self-marker will draw at.
        devLog('[DEV-GPS] watch emitted -> ${point.latitude}, ${point.longitude}');
        if (state.tracking) {
          unawaited(_maybeWrite(point, heartbeat: false));
        }
      },
      onError: (_) {
        state = state.copyWith(error: ErrorMessages.location);
      },
    );
  }

  /// Device heading when moving; otherwise the bearing between successive fixes
  /// (at least a few metres apart so GPS jitter does not spin the marker).
  double? _headingFor(LatLngPoint point) {
    final device = ref.read(locationServiceProvider).lastHeading;
    if (device != null) return device;
    final previous = _lastPoint;
    if (previous != null &&
        GeoUtils.distanceMeters(
              fromLat: previous.latitude,
              fromLng: previous.longitude,
              toLat: point.latitude,
              toLng: point.longitude,
            ) >=
            _minBearingMoveMeters) {
      return NavigationGeo.bearing(previous, point);
    }
    return state.heading;
  }

  static const _minBearingMoveMeters = 6.0;

  /// Keeps a stationary driver visible (the server hides drivers silent for
  /// 90 s); the gate spaces stationary writes far apart.
  void _ensureHeartbeat() {
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(GpsWriteGate.heartbeatCheckInterval, (_) {
      if (!state.tracking) return;
      final point = _lastPoint;
      if (point == null) return;
      unawaited(_maybeWrite(point, heartbeat: true));
    });
  }

  Future<void> _maybeWrite(LatLngPoint point, {required bool heartbeat}) async {
    if (!state.tracking || _writing || _ending) return;
    final driver = state.driver;
    if (driver == null) return;
    final now = DateTime.now().toUtc();
    if (!_gate.shouldWrite(
      latitude: point.latitude,
      longitude: point.longitude,
      now: now,
      heartbeat: heartbeat,
    )) {
      return;
    }
    _writing = true;
    _gate.markWritten(latitude: point.latitude, longitude: point.longitude, now: now);
    // [DEV-GPS] exact coordinates leaving for POST /api/v1/driver/location/.
    devLog('[DEV-GPS] POST driver/location lat=${point.latitude} lng=${point.longitude}');
    try {
      final seats = driver.availableSeats.clamp(0, 20);
      final updated = await ref.read(driverRepositoryProvider).updateLocation(
            driverId: driver.id,
            latitude: point.latitude,
            longitude: point.longitude,
            availableSeats: seats,
            heading: state.heading,
          );
      if (state.tracking) {
        state = state.copyWith(driver: updated, reconnecting: false, error: null);
      }
    } catch (e) {
      if (!_ending && state.tracking) {
        state = state.copyWith(
          reconnecting: true,
          error: e is AppException ? e.message : ErrorMessages.network,
        );
      }
    } finally {
      _writing = false;
    }
  }

  Future<void> changeSeats(int delta) async {
    final driver = state.driver;
    if (driver == null || _seatsWriting) return;
    final next = (driver.availableSeats + delta).clamp(0, 20);
    if (next == driver.availableSeats) return;
    _seatsWriting = true;
    try {
      final updated = await ref
          .read(driverRepositoryProvider)
          .updateSeats(driverId: driver.id, seats: next);
      state = state.copyWith(driver: updated);
    } finally {
      _seatsWriting = false;
    }
  }

  /// "أنا جاي": server-confirmed claim on one waiting passenger. Other users
  /// only learn of it through the realtime event the server publishes on
  /// commit; the response (render-ready) is merged locally for this driver so
  /// their own button flips even before that event arrives. Throws the server's
  /// Arabic message on conflict (another driver / already approaching / ...).
  Future<void> approachPassenger(String requestId) async {
    final updated = await ref.read(driverRepositoryProvider).approachPassenger(requestId);
    _mergeRequest(updated);
  }

  /// "إلغاء التوجه": release this driver's own claim.
  Future<void> cancelApproach(String requestId) async {
    final updated = await ref.read(driverRepositoryProvider).cancelApproach(requestId);
    _mergeRequest(updated);
  }

  void _mergeRequest(PassengerRequest updated) {
    final list = state.waiting;
    if (!list.any((r) => r.id == updated.id)) return;
    state = state.copyWith(
      waiting: [
        for (final r in list) r.id == updated.id ? updated.withLocationPreservedFrom(r) : r,
      ],
    );
  }

  /// "إنهاء السيرفس": one request, nothing before it. No GPS fix is needed, and
  /// neither the GPS teardown nor the informational shift report may sit in
  /// front of the request -- they run after the server has confirmed, so the
  /// driver disappears from passenger maps as fast as the network allows.
  Future<void> endService() async {
    final driver = state.driver;
    if (driver == null || state.loading) return;
    LatencyTrace.begin('end_service');
    state = state.copyWith(loading: true);
    _ending = true;
    _heartbeat?.cancel();
    _heartbeat = null;
    try {
      final ended = await ref.read(driverRepositoryProvider).endService(driver.id);
      final lastLat = state.liveGps?.latitude ?? driver.latitude;
      final lastLng = state.liveGps?.longitude ?? driver.longitude;
      state = state.copyWith(
        driver: ended,
        tracking: false,
        loading: false,
        waiting: const [],
        error: null,
      );
      // Off the critical path, after confirmation:
      unawaited(_stopGps());
      unawaited(() async {
        try {
          await ref.read(reportRepositoryProvider).create(
                driverId: driver.id,
                serviceId: driver.serviceId,
                type: ReportType.serviceEnded,
                latitude: lastLat,
                longitude: lastLng,
              );
        } catch (_) {
          // The shift report is informational; never blocks going offline.
        }
      }());
    } catch (e) {
      // Still on shift: resume the heartbeat we paused.
      if (state.tracking) _ensureHeartbeat();
      state = state.copyWith(
        loading: false,
        error: e is AppException ? e.message : 'فشل إنهاء الوردية',
      );
      rethrow;
    } finally {
      _ending = false;
      LatencyTrace.end();
    }
  }

  Future<void> _stopGps() async {
    _heartbeat?.cancel();
    _heartbeat = null;
    final gps = _gpsSub;
    _gpsSub = null;
    await gps?.cancel();
    await ref.read(locationServiceProvider).stop();
    _gate.reset();
  }

  Future<void> leaveScreen() async {
    if (state.tracking) {
      try {
        await endService();
      } catch (_) {
        // Leaving the screen still releases GPS and the subscription below.
      }
    }
    await _stopGps();
    final wait = _waitSub;
    _waitSub = null;
    await wait?.cancel();
    await ref.read(passengerRepositoryProvider).disposeWatch();
  }

  Future<void> _cleanup() async {
    final passengers = _passengers;
    final location = _location;
    _heartbeat?.cancel();
    _heartbeat = null;
    final wait = _waitSub;
    final gps = _gpsSub;
    _waitSub = null;
    _gpsSub = null;
    await wait?.cancel();
    await gps?.cancel();
    await passengers.disposeWatch();
    await location.stop();
  }
}

final driverControllerProvider =
    NotifierProvider<DriverController, DriverSession>(DriverController.new);
