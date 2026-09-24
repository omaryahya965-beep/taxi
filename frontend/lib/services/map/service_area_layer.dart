import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:latlong2/latlong.dart' show LatLng;

/// The outside-area mask and the light-blue service-area bubble, drawn by one
/// small painter instead of two `fm.PolygonLayer`s.
///
/// Why not `PolygonLayer`: on Flutter Web (CanvasKit, no MSAA) an
/// anti-aliased fill of a large concave path -- the mask covers the whole
/// viewport, the bubble most of it -- is rasterised into a coverage mask on
/// the CPU every frame, at full device resolution (~3 M pixels on a DPR 3
/// phone). Measured in a release build under mobile emulation, those two
/// fills plus the border were ~16 ms of a ~26 ms pan frame. `PolygonLayer`
/// has no way to turn anti-aliasing off, so the fills are drawn here with
/// `isAntiAlias = false`, which CanvasKit renders on the GPU (stencil, then
/// cover). The only pixels that differ are on the polygon edge, and the edge
/// is exactly where the anti-aliased border stroke is drawn on top, so the
/// result looks the same. See docs/MAPS_AND_GEO.md "Web rendering".
///
/// Display-only: [shapes] are the backend's persisted service-area polygon(s)
/// as served; validation and eligibility never read anything drawn here.
class ServiceAreaLayer extends StatelessWidget {
  ServiceAreaLayer({
    super.key,
    required this.shapes,
    required this.maskRing,
    required this.maskColor,
    required this.fillColor,
    required this.borderColor,
    required this.borderWidth,
  });

  /// Service-area outline(s); each is also a hole in the mask.
  final List<List<LatLng>> shapes;

  /// Outer boundary of the mask, well past the service bounds.
  final List<LatLng> maskRing;

  final Color maskColor;
  final Color fillColor;
  final Color borderColor;
  final double borderWidth;

  // Projected once at zoom 0; a frame only scales and offsets these, so no
  // per-frame spherical-mercator maths or allocation per point beyond the
  // Path itself. Keyed by CRS in case the map's CRS ever differs.
  final _projection = _ProjectionCache();

  @override
  Widget build(BuildContext context) {
    final camera = fm.MapCamera.of(context);
    return fm.MobileLayerTransformer(
      child: CustomPaint(
        size: camera.size,
        painter: _ServiceAreaPainter(camera: camera, layer: this),
      ),
    );
  }
}

class _ProjectionCache {
  fm.Crs? _crs;
  late List<Offset> ring;
  late List<List<Offset>> shapes;

  void ensure(fm.MapCamera camera, ServiceAreaLayer layer) {
    if (identical(_crs, camera.crs)) return;
    _crs = camera.crs;
    Offset p(LatLng ll) => camera.projectAtZoom(ll, 0);
    ring = [for (final ll in layer.maskRing) p(ll)];
    shapes = [
      for (final shape in layer.shapes) [for (final ll in shape) p(ll)],
    ];
  }
}

class _ServiceAreaPainter extends CustomPainter {
  _ServiceAreaPainter({required this.camera, required this.layer});

  final fm.MapCamera camera;
  final ServiceAreaLayer layer;

  @override
  void paint(Canvas canvas, Size size) {
    final cache = layer._projection..ensure(camera, layer);
    final scale = camera.crs.scale(camera.zoom) / camera.crs.scale(0);
    final origin = camera.pixelOrigin;
    List<Offset> screen(List<Offset> zoom0) => [
      for (final o in zoom0) o * scale - origin,
    ];

    final area = Path();
    for (final shape in cache.shapes) {
      area.addPolygon(screen(shape), true);
    }

    // Everything outside the service area: the ring with every shape cut out.
    final mask = Path()
      ..fillType = PathFillType.evenOdd
      ..addPolygon(screen(cache.ring), true)
      ..addPath(area, Offset.zero);
    canvas.drawPath(
      mask,
      Paint()
        ..color = layer.maskColor
        ..isAntiAlias = false,
    );

    canvas.drawPath(
      area,
      Paint()
        ..color = layer.fillColor
        ..isAntiAlias = false,
    );

    if (layer.borderWidth > 0) {
      canvas.drawPath(
        area,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = layer.borderColor
          ..strokeWidth = layer.borderWidth
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }
  }

  // Purely visual: never swallow a tap or drag meant for the map or a marker.
  @override
  bool? hitTest(Offset position) => false;

  @override
  bool shouldRepaint(_ServiceAreaPainter old) =>
      old.camera != camera || !identical(old.layer, layer);
}
