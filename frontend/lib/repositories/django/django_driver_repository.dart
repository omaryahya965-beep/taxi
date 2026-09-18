import 'dart:async';

import '../../core/constants/app_strings.dart';
import '../../core/utils/dev_log.dart';
import '../../core/errors/app_exception.dart';
import '../../core/utils/validators.dart';
import '../../models/driver_offer.dart';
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

  StreamController<DriverOffer?>? _offerController;
  StreamSubscription<RealtimeMessage>? _offerMessages;
  Timer? _offerExpiryTimer;
  DriverOffer? _offer;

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
  Future<Driver> startService({
    required Driver driver,
    required double latitude,
    required double longitude,
    Direction? direction,
  }) async {
    if (!Validators.isValidLatLng(latitude, longitude)) {
      throw const AppException(ErrorMessages.invalidCoordinates);
    }
    final serviceId = driver.serviceId.isNotEmpty ? driver.serviceId : (_serviceHint ?? '');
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

  /// Offers targeted at this driver, from the server's own `passengers` topic.
  ///
  /// Nothing here decides who may accept: the offer only exists because the
  /// server chose this driver, and acknowledging is refused server-side once
  /// it lapses. The local expiry timer just stops showing a dead card.
  @override
  Stream<DriverOffer?> watchOffer() {
    unawaited(_disposeOfferWatch());
    final controller = StreamController<DriverOffer?>.broadcast();
    _offerController = controller;

    void publish(DriverOffer? offer) {
      devLog('[DEV-OFFER] publish -> ${offer == null ? "null (no card)" : "offer ${offer.id} for request ${offer.requestId}"}');
      _offer = offer;
      _offerExpiryTimer?.cancel();
      if (offer != null) {
        // Drop the card by itself the moment the offer lapses, even if the
        // expiry event is delayed or lost.
        _offerExpiryTimer = Timer(offer.remaining, () {
          if (_offer?.id == offer.id) publish(null);
        });
      }
      if (!controller.isClosed) controller.add(offer);
    }

    // The authoritative offer snapshot, re-read on demand. Offer events are
    // not replayed after a disconnect, so this is the only way a driver whose
    // socket dropped (tab backgrounded, hot restart, token refresh) can learn
    // about an offer made while they were away.
    Future<void> loadSnapshot() async {
      try {
        final body = await backend.drivers.currentOffer();
        devLog('[DEV-OFFER] GET /driver/offer/ -> $body');
        final offer = DriverOffer.tryFromJson(
          (body['offer'] as Map?)?.cast<String, dynamic>(),
          request: (body['request'] as Map?)?.cast<String, dynamic>(),
        );
        if (!controller.isClosed && (offer == null || offer.isLive)) publish(offer);
      } catch (e) {
        // A failed snapshot must not break the dashboard; events still arrive.
        // [DEV-OFFER] but it must not fail *silently* while diagnosing either.
        devLog('[DEV-OFFER] GET /driver/offer/ FAILED: $e');
      }
    }

    _offerMessages = backend.driverRealtime().messages.listen((message) {
      // [DEV-OFFER] diagnostics, remove with the dev location override.
      if (message.type.startsWith('passenger_offer') || message.type == 'subscribed') {
        devLog('[DEV-OFFER] ws event=${message.type} data=${message.data}');
      }
      // Every (re)subscribe is the cue to re-read the authoritative offer,
      // exactly as the passenger/driver snapshot sync does for its own topic.
      if (message.type == 'subscribed') {
        unawaited(loadSnapshot());
        return;
      }
      switch (message.type) {
        case 'passenger_offer':
          final offer = DriverOffer.tryFromJson(message.data);
          devLog('[DEV-OFFER] parsed=${offer != null} isLive=${offer?.isLive} '
              'requestId=${offer?.requestId} expiresAt=${offer?.expiresAt}');
          if (offer != null && offer.isLive) publish(offer);
        case 'passenger_offer_expired':
        case 'passenger_offer_revoked':
          if (_offer?.requestId == message.data['request_id']) publish(null);
        case 'passenger_removed':
        case 'passenger_picked_up':
          // The passenger is gone: never keep an offer card for them.
          if (_offer?.requestId == message.data['id']) publish(null);
      }
    });

    // Initial snapshot: restores the card after a restart, and covers an
    // offer that already existed before this watch started.
    unawaited(loadSnapshot());

    return controller.stream;
  }

  @override
  Future<void> declineOffer(String requestId) async {
    await backend.drivers.declineOffer(requestId);
  }

  Future<void> _disposeOfferWatch() async {
    final messages = _offerMessages;
    final controller = _offerController;
    _offerMessages = null;
    _offerController = null;
    _offerExpiryTimer?.cancel();
    _offerExpiryTimer = null;
    _offer = null;
    await messages?.cancel();
    await controller?.close();
  }

  @override
  Future<PassengerRequest> acknowledgePassenger(String requestId) async {
    return DjangoMappers.passengerRequest(await backend.drivers.acknowledge(requestId));
  }

  @override
  Future<PassengerRequest> pickupPassenger(String requestId) async {
    return DjangoMappers.passengerRequest(await backend.drivers.pickup(requestId));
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
      await _disposeOfferWatch();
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
