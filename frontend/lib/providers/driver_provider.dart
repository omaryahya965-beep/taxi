import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/constants/app_strings.dart';
import '../core/errors/app_exception.dart';
import '../core/utils/dev_log.dart';
import '../core/utils/gps_write_gate.dart';
import '../core/utils/navigation_geo.dart';
import '../core/utils/validators.dart';
import '../models/driver_offer.dart';
import '../models/enums.dart';
import '../models/profile.dart';
import '../services/dev/dev_location_override.dart';
import '../services/location_service.dart';
import 'auth_provider.dart';
import 'service_provider.dart';

class DriverSession {
  const DriverSession({
    this.driver,
    this.direction = Direction.aToB,
    this.waiting = const [],
    this.acknowledged = const [],
    this.offer,
    this.liveGps,
    this.heading,
    this.tracking = false,
    this.loading = false,
    this.busyRequestIds = const {},
    this.error,
    this.reconnecting = false,
    this.offline = false,
    this.sessionExpired = false,
    this.permission = LocationPermissionUi.unknown,
  });

  final Driver? driver;
  final Direction direction;

  /// Both lists come from the same realtime keyed store (snapshot + deltas),
  /// so the waiting count and the map markers can never disagree.
  final List<PassengerRequest> waiting;
  final List<PassengerRequest> acknowledged;

  /// The passenger dispatch has offered to this driver, exclusively.
  /// Null whenever there is nothing this driver is allowed to accept.
  final DriverOffer? offer;

  /// The offered passenger, resolved against the live realtime store so the
  /// card follows their latest position rather than the offer's snapshot.
  PassengerRequest? get offeredRequest {
    final current = offer;
    if (current == null) return null;
    for (final request in waiting) {
      if (request.id == current.requestId) return request;
    }
    final fallback = current.request;
    return fallback != null && fallback.isActive ? fallback : null;
  }

  bool get hasLiveOffer => offer != null && offer!.isLive && offeredRequest != null;
  final LatLngPoint? liveGps;

  /// Direction of travel for the vehicle marker (degrees from north).
  final double? heading;
  final bool tracking;

  /// Start/end service in flight.
  final bool loading;

  /// Requests with an acknowledge/pickup call in flight.
  final Set<String> busyRequestIds;
  final String? error;
  final bool reconnecting;
  final bool offline;
  final bool sessionExpired;
  final LocationPermissionUi permission;

  DriverSession copyWith({
    Driver? driver,
    Direction? direction,
    List<PassengerRequest>? waiting,
    List<PassengerRequest>? acknowledged,
    DriverOffer? offer,
    bool clearOffer = false,
    LatLngPoint? liveGps,
    double? heading,
    bool? tracking,
    bool? loading,
    Set<String>? busyRequestIds,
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
      acknowledged: acknowledged ?? this.acknowledged,
      offer: clearOffer ? null : (offer ?? this.offer),
      liveGps: liveGps ?? this.liveGps,
      heading: heading ?? this.heading,
      tracking: tracking ?? this.tracking,
      loading: loading ?? this.loading,
      busyRequestIds: busyRequestIds ?? this.busyRequestIds,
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
  StreamSubscription<DriverOffer?>? _offerSub;
  StreamSubscription<LatLngPoint>? _gpsSub;
  Timer? _heartbeat;
  final _gate = GpsWriteGate();
  bool _writing = false;
  bool _seatsWriting = false;
  LatLngPoint? _lastPoint;

  @override
  DriverSession build() {
    ref.onDispose(() {
      unawaited(_cleanup());
    });
    Future.microtask(_hydrate);
    return const DriverSession(loading: false);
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
        direction: driver?.direction ?? Direction.aToB,
        tracking: isAlreadyActive,
        loading: false,
      );
      _listenWaiting(service.id);
      _listenOffers();
      final perm = await ref.read(locationServiceProvider).checkPermission();
      state = state.copyWith(permission: perm);
      if (perm == LocationPermissionUi.granted) {
        await _ensureGpsWatch();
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

  void _listenOffers() {
    unawaited(_offerSub?.cancel());
    _offerSub = ref.read(driverRepositoryProvider).watchOffer().listen(
      (offer) {
        state = offer == null ? state.copyWith(clearOffer: true) : state.copyWith(offer: offer);
        // [DEV-OFFER] why the card does or does not show, remove with the
        // dev location override.
        devLog('[DEV-OFFER] session.offer=${state.offer?.id} '
            'isLive=${state.offer?.isLive} '
            'offeredRequest=${state.offeredRequest?.id} '
            'waitingIds=${state.waiting.map((r) => r.id).toList()} '
            '=> hasLiveOffer=${state.hasLiveOffer}');
      },
      // An offer stream problem must never take the dashboard down: without a
      // card the driver simply sees no passenger to accept.
      onError: (Object _) => state = state.copyWith(clearOffer: true),
    );
  }

  /// "تخطي": hand the passenger back to dispatch for the next driver.
  Future<void> declineOffer() async {
    final current = state.offer;
    if (current == null || state.busyRequestIds.contains(current.requestId)) return;
    await _withRequestLock(current.requestId, () async {
      await ref.read(driverRepositoryProvider).declineOffer(current.requestId);
      if (state.offer?.id == current.id) state = state.copyWith(clearOffer: true);
    });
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
          acknowledged: [for (final r in list) if (r.status == RequestStatus.acknowledged && r.isActive) r],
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
      state = state.copyWith(waiting: const [], acknowledged: const []);
      _listenWaiting(updated.serviceId);
    }
  }

  Future<void> startService({Direction? direction}) async {
    if (state.loading) return;
    final driver = state.driver;
    if (driver == null || driver.vehicleNumber.isEmpty) {
      throw const AppException(ErrorMessages.vehicleRequired);
    }
    state = state.copyWith(loading: true, error: null);
    try {
      final targetDirection = direction ?? state.direction;
      final perm = await ensureLocation();
      if (perm != LocationPermissionUi.granted) {
        throw const AppException(ErrorMessages.location);
      }
      // Exact GPS fix; the server validates coordinates.
      final point = await ref.read(locationServiceProvider).getCurrent();
      _lastPoint = point;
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
    }
  }

  Future<T?> _withRequestLock<T>(String requestId, Future<T> Function() action) async {
    if (state.busyRequestIds.contains(requestId)) return null;
    state = state.copyWith(busyRequestIds: {...state.busyRequestIds, requestId});
    try {
      return await action();
    } finally {
      state = state.copyWith(
        busyRequestIds: {...state.busyRequestIds}..remove(requestId),
        error: state.error,
      );
    }
  }

  /// "أنا جاي". The realtime store applies the resulting event; the local
  /// update below only makes the change visible before the event arrives.
  Future<void> acknowledgePassenger(String requestId) async {
    await _withRequestLock(requestId, () async {
      final ack = await ref.read(driverRepositoryProvider).acknowledgePassenger(requestId);
      final consumed = state.offer?.requestId == requestId;
      state = state.copyWith(
        waiting: state.waiting.where((r) => r.id != requestId).toList(),
        acknowledged: [...state.acknowledged.where((r) => r.id != requestId), ack],
        clearOffer: consumed,
      );
    });
  }

  /// "تم الالتقاط".
  Future<void> pickupPassenger(String requestId) async {
    await _withRequestLock(requestId, () async {
      await ref.read(driverRepositoryProvider).pickupPassenger(requestId);
      state = state.copyWith(
        acknowledged: state.acknowledged.where((r) => r.id != requestId).toList(),
        driver: state.driver?.copyWith(
          availableSeats: (state.driver!.availableSeats - 1).clamp(0, 20),
        ),
      );
    });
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

  /// Push the current position immediately (bypassing the write gate), e.g.
  /// right before requesting a pickup route so the server routes from here.
  Future<void> syncLocationNow() async {
    final point = _lastPoint;
    final driver = state.driver;
    if (!state.tracking || point == null || driver == null) return;
    final now = DateTime.now().toUtc();
    _gate.markWritten(latitude: point.latitude, longitude: point.longitude, now: now);
    try {
      final updated = await ref.read(driverRepositoryProvider).updateLocation(
            driverId: driver.id,
            latitude: point.latitude,
            longitude: point.longitude,
            availableSeats: driver.availableSeats.clamp(0, 20),
            heading: state.heading,
          );
      if (state.tracking) state = state.copyWith(driver: updated);
    } catch (_) {
      // The routing call reports its own failure; location sync is best effort.
    }
  }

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
    if (!state.tracking || _writing) return;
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
    devLog('[DEV-GPS] POST /driver/location/ -> ${point.latitude}, ${point.longitude}');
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
      state = state.copyWith(
        reconnecting: true,
        error: e is AppException ? e.message : ErrorMessages.network,
      );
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

  Future<void> endService() async {
    final driver = state.driver;
    if (driver == null || state.loading) return;
    state = state.copyWith(loading: true);
    try {
      await _stopGps();
      try {
        await ref.read(reportRepositoryProvider).create(
              driverId: driver.id,
              serviceId: driver.serviceId,
              type: ReportType.serviceEnded,
              latitude: state.liveGps?.latitude ?? driver.latitude,
              longitude: state.liveGps?.longitude ?? driver.longitude,
            );
      } catch (_) {
        // The shift report is informational; never block going offline.
      }
      final ended =
          await ref.read(driverRepositoryProvider).endService(driver.id);
      state = state.copyWith(
        driver: ended,
        tracking: false,
        loading: false,
        waiting: const [],
        acknowledged: const [],
        error: null,
      );
    } catch (e) {
      state = state.copyWith(
        loading: false,
        error: e is AppException ? e.message : 'فشل إنهاء الوردية',
      );
      rethrow;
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
      await endService();
    } else {
      await _stopGps();
      final wait = _waitSub;
      final offers = _offerSub;
      _waitSub = null;
      _offerSub = null;
      await wait?.cancel();
      await offers?.cancel();
      await ref.read(passengerRepositoryProvider).disposeWatch();
    }
  }

  Future<void> _cleanup() async {
    _heartbeat?.cancel();
    _heartbeat = null;
    final wait = _waitSub;
    final offers = _offerSub;
    final gps = _gpsSub;
    _waitSub = null;
    _offerSub = null;
    _gpsSub = null;
    await wait?.cancel();
    await offers?.cancel();
    await gps?.cancel();
    await ref.read(passengerRepositoryProvider).disposeWatch();
    await ref.read(locationServiceProvider).stop();
  }
}

final driverControllerProvider =
    NotifierProvider<DriverController, DriverSession>(DriverController.new);
