import 'dart:async';

import '../../core/constants/app_strings.dart';
import '../../core/errors/app_exception.dart';
import '../../core/utils/validators.dart';
import '../../models/enums.dart';
import '../../models/profile.dart';
import '../../services/realtime/keyed_realtime_store.dart';
import '../../services/realtime/realtime_ws_client.dart';
import '../../services/realtime/snapshot_delta_sync.dart';
import '../driver_report_repository.dart';
import '../driver_repository.dart';
import 'django_backend.dart';
import 'django_mappers.dart';
import 'realtime_errors.dart';

/// Driver operations. The server derives the driver from the JWT, so the
/// `driverId`/`userId` arguments of the interface are never sent.
class DjangoDriverRepository implements DriverRepository {
  DjangoDriverRepository(this.backend);

  final DjangoBackend backend;

  /// How often locally-held drivers are re-checked against the server's
  /// visibility window (no network involved).
  static const fleetPruneInterval = Duration(seconds: 30);

  Driver? _me;
  String? _serviceHint;

  StreamController<List<Driver>>? _fleetController;
  SnapshotDeltaSync? _fleetSync;
  Timer? _fleetPrune;

  Driver _remember(Map<String, dynamic> json) {
    final driver = DjangoMappers.driver(json, fallbackServiceId: _serviceHint);
    _me = driver;
    return driver;
  }

  @override
  Future<Driver?> getByUserAndService({
    required String userId,
    required String serviceId,
  }) async {
    _serviceHint = serviceId;
    return _remember(await backend.drivers.me());
  }

  @override
  Future<Driver> upsertSetup({
    required String userId,
    required String serviceId,
    required String vehicleNumber,
    required int seats,
  }) async {
    if (vehicleNumber.trim().isEmpty) {
      throw const AppException(ErrorMessages.vehicleRequired);
    }
    _serviceHint = serviceId;
    return _remember(await backend.drivers.updateMe(
      vehicleNumber: vehicleNumber.trim(),
      availableSeats: seats.clamp(0, 20),
    ));
  }

  /// Drivers visible to passengers on one route + direction:
  /// REST snapshot, then `driver_updated` / `driver_removed` deltas.
  @override
  Stream<List<Driver>> watchActiveForService(String serviceId, {Direction? direction}) {
    unawaited(disposeWatch());
    final controller = StreamController<List<Driver>>.broadcast();
    final store = DriverFleetStore(fromJson: (j) => DjangoMappers.driver(j));
    final dir = direction ?? Direction.aToB;
    _fleetController = controller;
    var lastEmittedIds = <String>{};

    void emit({bool onlyIfVisibilityChanged = false}) {
      if (controller.isClosed) return;
      final visible = store.values.where((d) => d.isActiveNow()).toList();
      final ids = {for (final d in visible) d.id};
      if (onlyIfVisibilityChanged &&
          ids.length == lastEmittedIds.length &&
          ids.containsAll(lastEmittedIds)) {
        return;
      }
      lastEmittedIds = ids;
      controller.add(visible);
    }

    final sync = SnapshotDeltaSync(
      client: backend.activeRealtime(),
      subscription: RealtimeSubscription.fleet(serviceId: serviceId, direction: dir.value),
      loadSnapshot: () async {
        final rows = await backend.services.activeDrivers(
          serviceId,
          direction: dir.value,
          auth: backend.activeAuth,
        );
        store.replaceAll(rows.map((r) => DjangoMappers.driver(r)));
      },
      applyEvent: store.apply,
      emit: emit,
      onError: (e) => addRealtimeError(controller, e),
      onStatus: (status) => addStatusError(controller, status),
    );
    _fleetSync = sync;
    sync.start();
    // Drivers that stop reporting fade out even if no event says so.
    _fleetPrune = Timer.periodic(fleetPruneInterval, (_) => emit(onlyIfVisibilityChanged: true));
    return controller.stream;
  }

  @override
  Future<PassengerRequest> approachPassenger(String requestId) async =>
      DjangoMappers.passengerRequest(await backend.drivers.approach(requestId));

  @override
  Future<PassengerRequest> cancelApproach(String requestId) async =>
      DjangoMappers.passengerRequest(await backend.drivers.cancelApproach(requestId));

  @override
  Future<Driver> startService({
    required Driver driver,
    required double latitude,
    required double longitude,
    Direction? direction,
  }) async {
    if (!Validators.isValidLatLng(latitude, longitude)) {
      throw const AppException(ErrorMessages.invalidCoordinates);
    }
    // The hint is the line the driver has actually selected in this session;
    // `driver.serviceId` is whatever the server last stored on the record, so
    // after switching lines it is the *previous* service and must not win --
    // otherwise "ابدأ السيرفس" would start a shift on the old line.
    final hint = _serviceHint;
    final serviceId = (hint != null && hint.isNotEmpty) ? hint : driver.serviceId;
    _serviceHint = serviceId;
    return _remember(await backend.drivers.startService(
      serviceId: serviceId,
      direction: (direction ?? driver.direction ?? Direction.aToB).value,
      latitude: latitude,
      longitude: longitude,
      availableSeats: driver.availableSeats,
    ));
  }

  /// On shift, switching direction moves the driver to the other partition on
  /// the server (which also revokes and re-grants passenger events). Off shift
  /// the direction is only a local choice used when service starts.
  @override
  Future<Driver> updateDirection({
    required String driverId,
    required Direction direction,
  }) async {
    final me = _me ?? DjangoMappers.driver(await backend.drivers.me(), fallbackServiceId: _serviceHint);
    if (me.status != DriverStatus.offline && me.latitude != null && me.longitude != null) {
      return startService(driver: me, latitude: me.latitude!, longitude: me.longitude!, direction: direction);
    }
    return _me = me.copyWith(direction: direction);
  }

  @override
  Future<Driver> updateLocation({
    required String driverId,
    required double latitude,
    required double longitude,
    required int availableSeats,
    double? heading,
  }) async {
    if (!Validators.isValidLatLng(latitude, longitude)) {
      throw const AppException(ErrorMessages.invalidCoordinates);
    }
    return _remember(await backend.drivers.updateLocation(
      latitude: latitude,
      longitude: longitude,
      availableSeats: availableSeats,
      heading: heading,
    ));
  }

  @override
  Future<Driver> updateSeats({required String driverId, required int seats}) async {
    return _remember(await backend.drivers.updateMe(availableSeats: seats.clamp(0, 20)));
  }

  @override
  Future<Driver> endService(String driverId) async {
    return _remember(await backend.drivers.endService());
  }

  @override
  Future<void> disposeWatch() {
    // Detach synchronously so a watch started right after this call is untouched.
    _fleetPrune?.cancel();
    _fleetPrune = null;
    final sync = _fleetSync;
    final controller = _fleetController;
    _fleetSync = null;
    _fleetController = null;
    return () async {
      await sync?.stop();
      await controller?.close();
    }();
  }
}

class DjangoDriverReportRepository implements DriverReportRepository {
  DjangoDriverReportRepository(this.backend);

  final DjangoBackend backend;

  @override
  Future<void> create({
    required String driverId,
    required String serviceId,
    required ReportType type,
    double? latitude,
    double? longitude,
  }) {
    return backend.drivers.report(reportType: type.value, latitude: latitude, longitude: longitude);
  }
}
