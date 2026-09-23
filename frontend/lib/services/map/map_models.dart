import 'dart:collection';

enum MapMarkerKind {
  driver,
  passenger,
  passengerWaiting,
  user,

  /// The signed-in driver's own vehicle (rotates with heading).
  driverSelf,

  /// The passenger's movable "meet me here" pickup marker, shown only while
  /// choosing/confirming a pickup point (before "أنا هون" is confirmed).
  /// Distinct from [user] (the live GPS dot) and [passenger] (the already
  /// confirmed presence once waiting).
  pickupSelection,
}

/// Marker id for the one pickup-selection marker, shared by the provider that
/// builds it and the map view that makes it draggable.
const String kPickupSelectionMarkerId = 'pickup-selection';

enum MarkerBadge { coming, mine, claimed }

class MapLatLng {
  const MapLatLng(this.latitude, this.longitude);
  final double latitude;
  final double longitude;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MapLatLng &&
          runtimeType == other.runtimeType &&
          latitude == other.latitude &&
          longitude == other.longitude;

  @override
  int get hashCode => latitude.hashCode ^ longitude.hashCode;

  @override
  String toString() => 'MapLatLng($latitude, $longitude)';
}

class MapMarkerData {
  const MapMarkerData({
    required this.id,
    required this.position,
    required this.kind,
    this.title,
    this.status,
    this.subtitle,
    this.heading,
    this.badge,
  });

  final String id;
  final MapLatLng position;
  final MapMarkerKind kind;
  final String? title;
  final String? status;
  final String? subtitle;

  /// Direction of travel in degrees from north; rotates vehicle markers.
  final double? heading;

  /// Lightweight "أنا جاي" state, drawn as one small pill on the marker:
  /// [MarkerBadge.coming] (passenger's map: this driver is coming to you),
  /// [MarkerBadge.mine] (driver's map: you are heading to this passenger),
  /// [MarkerBadge.claimed] (driver's map: another driver already is).
  final MarkerBadge? badge;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MapMarkerData &&
          id == other.id &&
          position == other.position &&
          kind == other.kind &&
          title == other.title &&
          status == other.status &&
          subtitle == other.subtitle &&
          heading == other.heading &&
          badge == other.badge;

  @override
  int get hashCode => Object.hash(id, position, kind, title, status, subtitle, heading, badge);
}

/// Read-only marker list with value equality, so providers that recompute an
/// identical set of markers do not trigger map rebuilds.
class MarkerList extends ListBase<MapMarkerData> {
  MarkerList(List<MapMarkerData> markers) : _items = List.unmodifiable(markers);

  final List<MapMarkerData> _items;

  @override
  int get length => _items.length;

  @override
  set length(int newLength) => throw UnsupportedError('MarkerList is read-only');

  @override
  MapMarkerData operator [](int index) => _items[index];

  @override
  void operator []=(int index, MapMarkerData value) =>
      throw UnsupportedError('MarkerList is read-only');

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! MarkerList || other.length != length) return false;
    for (var i = 0; i < length; i++) {
      if (_items[i] != other._items[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_items);
}
