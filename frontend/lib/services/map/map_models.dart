import 'dart:collection';

enum MapMarkerKind {
  driver,
  passenger,
  passengerWaiting,
  passengerAcknowledged,
  passengerPickedUp,
  user,

  /// The signed-in driver's own vehicle (rotates with heading).
  driverSelf,
}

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
    this.acknowledgedByMe = false,
    this.heading,
    this.highlighted = false,
  });

  final String id;
  final MapLatLng position;
  final MapMarkerKind kind;
  final String? title;
  final String? status;
  final String? subtitle;
  final bool acknowledgedByMe;

  /// Direction of travel in degrees from north; rotates vehicle markers.
  final double? heading;

  /// Emphasised marker (e.g. the driver coming to this passenger).
  final bool highlighted;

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
          acknowledgedByMe == other.acknowledgedByMe &&
          heading == other.heading &&
          highlighted == other.highlighted;

  @override
  int get hashCode =>
      Object.hash(id, position, kind, title, status, subtitle, acknowledgedByMe, heading, highlighted);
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


enum MapLineStyle {
  /// Fixed service route: subtle, always visible.
  serviceRoute,

  /// Driver pickup navigation: strong.
  pickupNavigation,

  /// Passenger view of the driver's way in: light.
  pickupPreview,

  /// No road route available (routing failed): dashed straight hint.
  pickupFallback,
}

/// A line overlay. [points] identity is used for render caching, so pass the
/// same list instance while the geometry is unchanged.
class MapLine {
  const MapLine({required this.id, required this.points, required this.style});

  final String id;
  final List<MapLatLng> points;
  final MapLineStyle style;
}
