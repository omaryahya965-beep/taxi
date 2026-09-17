import 'map_models.dart';

/// Vendor-agnostic map camera used by the dashboards.
abstract mixin class MapController {
  Future<void> moveTo(MapLatLng target, {double zoom = 15});

  Future<void> recenter(MapLatLng target, {double zoom = 15});

  Future<void> fitBounds(
    MapLatLng southWest,
    MapLatLng northEast, {
    double padding = 32.0,
  }) {
    return moveTo(
      MapLatLng(
        (southWest.latitude + northEast.latitude) / 2,
        (southWest.longitude + northEast.longitude) / 2,
      ),
    );
  }

  /// Frame all [points] (e.g. driver + passenger + pickup route).
  Future<void> fitPoints(List<MapLatLng> points, {double padding = 64.0}) async {}

  /// Keep [target] centred without changing the user's zoom level.
  Future<void> follow(MapLatLng target) async {}

  Future<void> zoomBy(double delta) async {}

  void onCameraIdle(void Function() callback) {}
}
