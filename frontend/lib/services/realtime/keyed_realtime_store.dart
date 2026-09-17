import '../../models/enums.dart';
import '../../models/profile.dart';
import 'realtime_ws_client.dart';

/// Keyed (O(1)) state for waiting passengers, built from one authoritative
/// snapshot plus realtime deltas.
///
/// Removals leave a short-lived tombstone so a snapshot that was read from the
/// database *before* a cancel/pickup/expiry cannot resurrect the marker.
class PassengerRequestStore {
  PassengerRequestStore({
    required this.fromJson,
    this.tombstoneTtl = const Duration(minutes: 10),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final PassengerRequest Function(Map<String, dynamic>) fromJson;
  final Duration tombstoneTtl;
  final DateTime Function() _clock;

  final Map<String, PassengerRequest> _items = {};
  final Map<String, ({DateTime updatedAt, DateTime storedAt})> _tombstones = {};

  static const addOrUpdateEvents = {
    'passenger_added',
    'passenger_updated',
    'passenger_acknowledged',
  };
  static const removalEvents = {'passenger_removed', 'passenger_picked_up'};

  /// Carries only `{id, has_pending_offer}` -- a flag patch, not a full
  /// request payload, so it is applied separately from [addOrUpdateEvents].
  static const offerStatusEvent = 'passenger_offer_status';

  Map<String, PassengerRequest> get items => Map.unmodifiable(_items);

  List<PassengerRequest> get values {
    final list = _items.values.toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return list;
  }

  List<PassengerRequest> get waiting =>
      values.where((r) => r.status == RequestStatus.waiting).toList();

  List<PassengerRequest> get acknowledged =>
      values.where((r) => r.status == RequestStatus.acknowledged).toList();

  bool get isEmpty => _items.isEmpty;

  void clear() {
    _items.clear();
  }

  /// Replace everything with a fresh snapshot (initial load or after reconnect).
  void replaceAll(Iterable<PassengerRequest> snapshot) {
    _pruneTombstones();
    _items.clear();
    for (final req in snapshot) {
      if (!req.isActive || _isTombstoned(req)) continue;
      _items[req.id] = req;
    }
  }

  /// Apply one server event. Returns true when state changed.
  bool apply(RealtimeMessage message) {
    final data = message.data;
    final id = data['id'] as String?;
    if (id == null) return false;

    if (message.type == offerStatusEvent) {
      // A flag patch on whatever is already stored: never says which driver
      // holds the offer, so there is nothing here to reconstruct a full
      // request from if the item is not already known locally.
      final hasPending = data['has_pending_offer'] as bool?;
      final existing = _items[id];
      if (existing == null || hasPending == null || existing.hasPendingOffer == hasPending) {
        return false;
      }
      _items[id] = existing.copyWith(hasPendingOffer: hasPending);
      return true;
    }

    if (removalEvents.contains(message.type)) {
      // Removal payloads are minimal ({id, status, updated_at}).
      final updatedAt = DateTime.tryParse(data['updated_at'] as String? ?? '');
      _tombstones[id] = (
        updatedAt: updatedAt ?? _clock().toUtc(),
        storedAt: _clock(),
      );
      return _items.remove(id) != null;
    }

    if (!addOrUpdateEvents.contains(message.type)) return false;
    final req = _tryParse(data);
    if (req == null) return false;
    if (!req.isActive) {
      return _items.remove(id) != null;
    }
    if (_isTombstoned(req)) return false;
    final existing = _items[id];
    if (existing != null && existing.updatedAt.isAfter(req.updatedAt)) {
      return false; // out-of-order delivery of an older state
    }
    // A partition-wide broadcast withholds the exact point for anyone but the
    // offer holder; that must never erase a location this driver legitimately
    // already has from their own targeted offer/accept response.
    _items[id] = req.withLocationPreservedFrom(existing);
    return true;
  }

  /// Drop requests whose expiry passed locally (the server job may lag).
  bool pruneExpired() {
    final before = _items.length;
    _items.removeWhere((_, r) => !r.isActive);
    return _items.length != before;
  }

  bool _isTombstoned(PassengerRequest req) {
    final stone = _tombstones[req.id];
    return stone != null && !req.updatedAt.isAfter(stone.updatedAt);
  }

  void _pruneTombstones() {
    final cutoff = _clock().subtract(tombstoneTtl);
    _tombstones.removeWhere((_, t) => t.storedAt.isBefore(cutoff));
  }

  PassengerRequest? _tryParse(Map<String, dynamic> data) {
    try {
      return fromJson(data);
    } catch (_) {
      return null;
    }
  }
}

/// Keyed state for drivers visible on a route partition.
class DriverFleetStore {
  DriverFleetStore({required this.fromJson});

  final Driver Function(Map<String, dynamic>) fromJson;
  final Map<String, Driver> _items = {};

  List<Driver> get values => _items.values.toList(growable: false);

  void replaceAll(Iterable<Driver> snapshot) {
    _items
      ..clear()
      ..addEntries(snapshot.map((d) => MapEntry(d.id, d)));
  }

  bool apply(RealtimeMessage message) {
    final data = message.data;
    final id = data['id'] as String?;
    if (id == null) return false;
    if (message.type == 'driver_removed') {
      return _items.remove(id) != null;
    }
    if (message.type != 'driver_updated') return false;
    final Driver driver;
    try {
      driver = fromJson(data);
    } catch (_) {
      return false;
    }
    if (driver.status == DriverStatus.offline) {
      return _items.remove(id) != null;
    }
    final existing = _items[id];
    if (existing != null && existing.updatedAt.isAfter(driver.updatedAt)) {
      return false;
    }
    _items[id] = driver;
    return true;
  }
}
