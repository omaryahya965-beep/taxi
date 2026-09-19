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
import 'device_location_provider.dart';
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
    this.gpsReady = false,
    this.gpsFailed = false,
  });

  /// The last attempt to get a fix failed (GPS off / no signal). Start is then
  /// offered again (a tap retries and reports the error) instead of staying
  /// stuck on the locating state.
  final bool gpsFailed;

  /// A usable (within the freshness window) location is already prepared, so
  /// "ابدأ السيرفس" can send immediately. False while the first fix is still
  /// being acquired and again if the prepared fix ages out.
  final bool gpsReady;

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
    bool? gpsReady,
    bool? gpsFailed,
  }) {
    return DriverSession(
      gpsFailed: gpsFailed ?? this.gpsFailed,
      gpsReady: gpsReady ?? this.gpsReady,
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

  /// Set from the moment "إنهاء السيرفس" is tapped until it resolves, so no
  /// heartbeat/location write can race the end request.
  bool _ending = false;

  late final PassengerRepository _passengers;
  late final DeviceLocationSession _device;
  bool _disposed = false;

  /// Bumped on every line change so a slower, superseded switch/hydrate can
  /// never overwrite (or tear down) the state of the newer one.
  int _gen = 0;

  /// The line this controller last hydrated (id, direction) and its driver
  /// record. Re-selecting exactly that line reuses it instead of wiping and
  /// refetching everything.
  String? _loadedServiceId;
  Direction? _loadedDirection;
  Driver? _loadedDriver;

  /// The physical fix lives in [DeviceLocationSession], not here: choosing,
  /// clearing or re-choosing a line never touches it. "ابدأ السيرفس" reuses the
  /// session's fix when it is fresh (same 2-minute rule) and only otherwise
  /// awaits the one shared in-flight request.
  LatLngPoint? _freshFix() => _device.freshFix;

  void _syncReadiness() {
    if (_disposed) return;
    final ready = _device.ready.value;
    final failed = _device.failed.value;
    if (ready != state.gpsReady || failed != state.gpsFailed) {
      state = state.copyWith(gpsReady: ready, gpsFailed: failed);
    }
  }

  /// Dashboard/hydrate warm-up: permission, then the shared session's stream
  /// and fix preparation. Nothing here is specific to a service, and a fix
  /// that already exists is simply preserved.
  Future<LocationPermissionUi> _warmLocation() async {
    LatencyTrace.stage('driver-warm-begin');
    final perm = await _device.service.checkPermission();
    if (_disposed) return perm;
    LatencyTrace.stage('permission-checked $perm');
    state = state.copyWith(permission: perm);
    if (perm == LocationPermissionUi.granted) {
      unawaited(_device.prepare());
      _ensureGpsWatch();
    }
    return perm;
  }

  @override
  DriverSession build() {
    // Captured now: a ref cannot be read while/after the provider is disposed,
    // and _cleanup (also run from onDispose) needs both.
    _passengers = ref.read(passengerRepositoryProvider);
    _device = ref.read(deviceLocationProvider);
    _device.ready.addListener(_syncReadiness);
    _device.failed.addListener(_syncReadiness);
    ref.onDispose(() {
      _disposed = true;
      _device.ready.removeListener(_syncReadiness);
      _device.failed.removeListener(_syncReadiness);
      unawaited(_cleanup());
    });
    ref.listen<ServiceRoute?>(selectedServiceProvider, (previous, next) {
      if (previous?.id == next?.id) return;
      devLog('[GPS-LIFECYCLE] service-change old=${previous?.id} new=${next?.id}');
      unawaited(_switchService());
    });
    Future.microtask(_hydrate);
    return DriverSession(
      loading: false,
      direction: _chosenDirection(),
      gpsReady: _device.ready.value,
      gpsFailed: _device.failed.value,
    );
  }

  Direction _chosenDirection() =>
      ref.read(selectedServiceProvider.notifier).chosenDirection;

  /// Service state only: leave the previous line's realtime partition, drop its
  /// markers/waiting list and driver record. The device location (fix, stream,
  /// readiness, permission) is deliberately NOT touched -- a physical position
  /// is not invalid because another line was chosen. The UI only allows this
  /// while off shift (and the server refuses a second shift anyway -- see
  /// drivers/shift.py), so no live shift is abandoned.
  Future<void> _switchService() async {
    final gen = ++_gen;
    await _cleanup();
    if (gen != _gen || _disposed) return;
    state = DriverSession(
      loading: false,
      direction: _chosenDirection(),
      permission: state.permission,
      gpsReady: _device.ready.value,
      gpsFailed: _device.failed.value,
      liveGps: state.liveGps,
      heading: state.heading,
    );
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
    final gen = _gen;
    // [DEV-GPS] identity + which location source this session resolved to.
    logDevLocationOverrideStatus(driverEmail: user.email);
    final sameLine =
        _loadedServiceId == service.id && _loadedDirection == _chosenDirection();
    if (sameLine && _loadedDriver != null) {
      // Same line + direction re-selected: the driver record is already known,
      // so Start is available at once; the refetch below only refreshes it.
      devLog('[GPS-LIFECYCLE] same-service-noop');
      state = state.copyWith(driver: _loadedDriver);
    }
    // Location warm-up starts NOW, in parallel with the driver REST fetch --
    // not after it, and never on the Start tap.
    final permFuture = _warmLocation();
    try {
      final driver = await ref.read(driverRepositoryProvider).getByUserAndService(
            userId: user.id,
            serviceId: service.id,
          );
      if (gen != _gen || _disposed) return;
      final isAlreadyActive =
          driver != null && driver.status != DriverStatus.offline;
      _loadedServiceId = service.id;
      _loadedDirection = _chosenDirection();
      _loadedDriver = driver;
      state = DriverSession(
        driver: driver,
        // On shift, the server's stored direction is the one the driver is
        // actually live in; off shift it is only a leftover, so the direction
        // chosen with the line wins.
        direction:
            (isAlreadyActive ? driver.direction : null) ?? _chosenDirection(),
        tracking: isAlreadyActive,
        loading: false,
        // Keep what the warm-up already learned.
        permission: state.permission,
        gpsReady: _device.ready.value,
        gpsFailed: _device.failed.value,
        liveGps: state.liveGps,
        heading: state.heading,
      );
      _listenWaiting(service.id);
      final perm = await permFuture;
      if (gen != _gen || _disposed) return;
      if (perm == LocationPermissionUi.granted && isAlreadyActive) {
        _ensureHeartbeat();
      }
    } catch (e) {
      if (gen != _gen || _disposed) return;
      state = DriverSession(
        loading: false,
        error: e is AppException ? e.message : ErrorMessages.network,
        offline: true,
        permission: state.permission,
        gpsReady: _device.ready.value,
        gpsFailed: _device.failed.value,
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
    final perm = await _device.service.requestPermission();
    state = state.copyWith(permission: perm);
    if (perm == LocationPermissionUi.granted) {
      unawaited(_device.prepare());
      _ensureGpsWatch();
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
      // (Awaits the warm-up's in-flight request if there is one, rather than
      // starting a second OS request.)
      final reused = _freshFix();
      devLog('[GPS-LIFECYCLE] start-tap gpsReady=${_device.ready.value} '
          'reused=${reused != null}');
      final point = reused ?? await _device.acquire();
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
      _ensureGpsWatch();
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

  /// Listen to the shared device-location session (and make sure its one OS
  /// stream is running). Cancelling this subscription only detaches this
  /// controller; it never stops the device stream or forgets the fix.
  void _ensureGpsWatch() {
    _device.ensureWatch(
      intervalSeconds: MapConstants.locationIntervalSeconds,
      distanceFilter: MapConstants.locationDistanceFilterMeters,
    );
    if (_gpsSub != null) return;
    // [DEV-GPS] diagnostics, remove with the dev location override.
    devLog('[DEV-GPS] watch source = ${_device.service.runtimeType}');
    _gpsSub = _device.fixes.listen((point) {
      final heading = _headingFor(point);
      _lastPoint = point;
      state = state.copyWith(liveGps: point, heading: heading);
      // [DEV-GPS] what the self-marker will draw at.
      devLog('[DEV-GPS] watch emitted -> ${point.latitude}, ${point.longitude}');
      if (state.tracking) {
        unawaited(_maybeWrite(point, heartbeat: false));
      }
    });
  }

  /// Device heading when moving; otherwise the bearing between successive fixes
  /// (at least a few metres apart so GPS jitter does not spin the marker).
  double? _headingFor(LatLngPoint point) {
    final device = _device.service.lastHeading;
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
      // Off the critical path, after confirmation. Ending the shift makes the
      // driver operationally inactive; it does NOT forget the device location
      // (the shared session keeps its fix and stream, so a restart is instant).
      _pauseTracking();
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

  /// Stop writing locations to the server (heartbeat + write gate). The
  /// device location session is untouched.
  void _pauseTracking() {
    _heartbeat?.cancel();
    _heartbeat = null;
    _gate.reset();
  }

  Future<void> leaveScreen() async {
    if (state.tracking) {
      try {
        await endService();
      } catch (_) {
        // Leaving the screen still releases the subscription below.
      }
    }
    _pauseTracking();
    final gps = _gpsSub;
    _gpsSub = null;
    await gps?.cancel();
    final wait = _waitSub;
    _waitSub = null;
    await wait?.cancel();
    await ref.read(passengerRepositoryProvider).disposeWatch();
  }

  /// Service-scoped teardown only (realtime partition, tracking writes). The
  /// device-location session is shared and outlives every service change.
  Future<void> _cleanup() async {
    final passengers = _passengers;
    _heartbeat?.cancel();
    _heartbeat = null;
    final wait = _waitSub;
    final gps = _gpsSub;
    _waitSub = null;
    _gpsSub = null;
    await wait?.cancel();
    await gps?.cancel();
    await passengers.disposeWatch();
  }
}

final driverControllerProvider =
    NotifierProvider<DriverController, DriverSession>(DriverController.new);
