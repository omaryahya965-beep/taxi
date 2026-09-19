import 'dart:async';

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/service_provider.dart';
import '../map/map_models.dart';

/// DEV/PROFILE ONLY -- synthetic live markers for measuring map scalability on
/// a physical device (`flutter run --profile`). Inert unless launched with a
/// compile-time define, and never active in a release build:
///
///     flutter run --profile -d <id> --dart-define=DEV_SYNTHETIC_MARKERS=250
///
/// Optional `--dart-define=DEV_SYNTHETIC_MODE=` (default `one`):
///   * `idle`     -- markers only, no updates
///   * `one`      -- one random marker moves every second
///   * `burst50`  -- every 3 s, 50 updates 5 ms apart
///   * `burst100` -- every 3 s, 100 updates 5 ms apart
///
/// The markers are placed inside the selected service's own bounds and are
/// merged in *after* the real ones, so the real pipeline (provider -> marker
/// list -> map) is what gets exercised. With no define this provider yields
/// an empty list and costs nothing.
const int _count = int.fromEnvironment('DEV_SYNTHETIC_MARKERS');
const String _mode = String.fromEnvironment('DEV_SYNTHETIC_MODE', defaultValue: 'one');

bool get syntheticMarkersEnabled => !kReleaseMode && _count > 0;

class SyntheticMarkersNotifier extends Notifier<List<MapMarkerData>> {
  Timer? _timer;
  int _seed = 12345;

  double _rand() {
    _seed = (_seed * 1103515245 + 12345) & 0x7fffffff;
    return _seed / 0x7fffffff;
  }

  @override
  List<MapMarkerData> build() {
    ref.onDispose(() => _timer?.cancel());
    _timer?.cancel();
    if (!syntheticMarkersEnabled) return const [];
    final b = ref.watch(routeConfigProvider).valueOrNull?.bounds;
    if (b == null) return const [];
    final markers = [
      for (var i = 0; i < _count; i++)
        MapMarkerData(
          id: 'synth-$i',
          position: MapLatLng(
            b.swLat + (b.neLat - b.swLat) * _rand(),
            b.swLng + (b.neLng - b.swLng) * _rand(),
          ),
          kind: MapMarkerKind.driver,
          title: 'S$i',
          status: 'available',
          subtitle: '${1 + i % 6}',
        ),
    ];
    _start(b.swLat, b.neLat, b.swLng, b.neLng);
    return markers;
  }

  void _start(double s, double n, double w, double e) {
    if (_mode == 'idle') return;
    final burst = _mode == 'burst50' ? 50 : (_mode == 'burst100' ? 100 : 0);
    void moveOne() {
      final i = (_rand() * _count).floor() % _count;
      final next = [...state];
      next[i] = MapMarkerData(
        id: 'synth-$i',
        position: MapLatLng(s + (n - s) * _rand(), w + (e - w) * _rand()),
        kind: MapMarkerKind.driver,
        title: 'S$i',
        status: 'available',
        subtitle: '${1 + i % 6}',
      );
      state = next;
    }

    if (burst == 0) {
      _timer = Timer.periodic(const Duration(seconds: 1), (_) => moveOne());
    } else {
      _timer = Timer.periodic(const Duration(seconds: 3), (_) {
        for (var k = 0; k < burst; k++) {
          Timer(Duration(milliseconds: 5 * k), moveOne);
        }
      });
    }
  }
}

final syntheticMarkersProvider =
    NotifierProvider<SyntheticMarkersNotifier, List<MapMarkerData>>(SyntheticMarkersNotifier.new);
