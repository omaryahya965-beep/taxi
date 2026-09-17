/// Zoom levels used when no service configuration is loaded yet. Geographic
/// focus (center, bounds, service area) always comes from the service's
/// RouteConfig, never from constants here.
class MapCamera {
  MapCamera._();

  static const localZoom = 17.15;
  static const locationZoom = 18.0;
  static const minZoom = 13.5;
  static const maxZoom = 19.5;
}
