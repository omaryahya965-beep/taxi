import 'dart:async';

import '../../core/constants/app_strings.dart';
import '../../core/errors/app_exception.dart';
import '../../core/network/auth_session_manager.dart';
import '../../core/utils/validators.dart';
import '../../models/enums.dart';
import '../../models/profile.dart';
import '../../services/realtime/keyed_realtime_store.dart';
import '../../services/realtime/realtime_ws_client.dart';
import '../../services/realtime/snapshot_delta_sync.dart';
import '../passenger_repository.dart';
import 'django_backend.dart';
import 'django_mappers.dart';
import 'realtime_errors.dart';

class DjangoPassengerRepository implements PassengerRepository {
  DjangoPassengerRepository(this.backend);

  final DjangoBackend backend;

  /// Local expiry check for held requests (no network involved); the server
  /// also broadcasts `passenger_removed` when its expiry job runs.
  static const expiryPruneInterval = Duration(seconds: 30);

  StreamController<List<PassengerRequest>>? _controller;
  SnapshotDeltaSync? _sync;
  Timer? _pruneTimer;
  PassengerRequestStore? _store;

  @override
  Future<PassengerRequest?> activeFor({
    required String passengerId,
    required String serviceId,
    Direction? direction,
  }) async {
    final json = await backend.passengers.currentRequest(serviceId, direction: direction?.value);
    if (json == null) return null;
    final req = DjangoMappers.passengerRequest(json);
    return req.isActive ? req : null;
  }

  /// Realtime list of active requests, scoped by who is signed in:
  ///
  /// * driver    → every active request in the driver's own partition
  ///               (service + direction derived by the server), via the
  ///               `passengers` topic and the `driver/passengers` snapshot;
  /// * passenger → the passenger's own active request for [serviceId] +
  ///               [direction], via `my_requests` and `request/current`.
  @override
  Stream<List<PassengerRequest>> watchWaiting(String serviceId, {Direction? direction}) {
    unawaited(disposeWatch());
    final controller = StreamController<List<PassengerRequest>>.broadcast();
    final store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
    _controller = controller;
    _store = store;

    void emit() {
      if (!controller.isClosed) controller.add(List.unmodifiable(store.values));
    }

    final SnapshotDeltaSync sync;
    if (backend.session.role == SessionRole.driver) {
      sync = SnapshotDeltaSync(
        client: backend.driverRealtime(),
        subscription: const RealtimeSubscription.passengers(),
        loadSnapshot: () async {
          final rows = await backend.drivers.passengers();
          store.replaceAll(rows.map(DjangoMappers.passengerRequest));
        },
        applyEvent: store.apply,
        emit: emit,
        // Off shift or partition changed: nothing is visible until re-subscribed.
        onUnavailable: (_) {
          store.clear();
          emit();
        },
        onError: (e) => addRealtimeError(controller, e),
        onStatus: (status) => addStatusError(controller, status),
      );
    } else {
      bool inScope(RealtimeMessage m) =>
          m.serviceId == serviceId && (direction == null || m.direction == direction.value);
      sync = SnapshotDeltaSync(
        client: backend.guestRealtime(),
        subscription: const RealtimeSubscription.myRequests(),
        loadSnapshot: () async {
          final current = await activeFor(passengerId: '', serviceId: serviceId, direction: direction);
          store.replaceAll([?current]);
        },
        applyEvent: (m) => inScope(m) && store.apply(m),
        emit: emit,
        onError: (e) => addRealtimeError(controller, e),
        onStatus: (status) => addStatusError(controller, status),
      );
    }
    _sync = sync;
    sync.start();
    _pruneTimer = Timer.periodic(expiryPruneInterval, (_) {
      if (store.pruneExpired()) emit();
    });
    return controller.stream;
  }

  @override
  Future<PassengerRequest> waitHere({
    required String passengerId,
    required String serviceId,
    required double latitude,
    required double longitude,
    Direction? direction,
  }) async {
    if (!Validators.isValidLatLng(latitude, longitude)) {
      throw const AppException(ErrorMessages.invalidCoordinates);
    }
    final json = await backend.passengers.waitHere(
      serviceId: serviceId,
      direction: (direction ?? Direction.aToB).value,
      latitude: latitude,
      longitude: longitude,
    );
    final store = _store;
    if (store != null && store.apply(RealtimeMessage({'type': 'passenger_updated', 'data': json}))) {
      _controller?.add(List.unmodifiable(store.values));
    }
    return DjangoMappers.passengerRequest(json);
  }

  /// Server-validated cancel. The server broadcasts the removal to drivers;
  /// local state changes only after the server confirmed.
  @override
  Future<void> cancel(String requestId) async {
    final json = await backend.passengers.cancel(requestId);
    final store = _store;
    if (store != null && store.apply(RealtimeMessage({'type': 'passenger_removed', 'data': json}))) {
      _controller?.add(List.unmodifiable(store.values));
    }
  }

  @override
  Future<void> heartbeat(String requestId) async {
    await backend.passengers.heartbeat(requestId);
    // No store update needed: the response carries the same fields as
    // before, just a later expires_at, and nothing observable to the UI
    // changes -- a 409 (handled by the caller) is what signals the request
    // is actually gone.
  }

  @override
  Future<void> disposeWatch() {
    // Detach synchronously so a watch started right after this call is untouched.
    _pruneTimer?.cancel();
    _pruneTimer = null;
    final sync = _sync;
    final controller = _controller;
    _sync = null;
    _controller = null;
    _store = null;
    return () async {
      await sync?.stop();
      await controller?.close();
    }();
  }
}
