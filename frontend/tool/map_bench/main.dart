// Release-web benchmark harness for the live map. NOT part of the app: it is a
// separate entrypoint, built only on demand with
//
//   flutter build web --release -t tool/map_bench/main.dart -o build/map_bench
//
// and driven by tool/map_bench/run_bench.mjs (Chrome DevTools Protocol). It
// renders the production OsmLiveMapView with a real service's geometry (a
// saved GET /api/v1/services/<id>/ response, served next to the page as
// bench/<svc>.json) and N synthetic markers, then runs scripted phases while
// recording per-frame timings. Query parameters:
//
//   svc=<name>        geometry file bench/<name>.json (required)
//   n=<int>           synthetic marker count (default 0)
//   seq=<phase:secs>  comma separated, phases: idle|pan|zoom|one|burst
//   zoom=<double>     camera zoom for pan/idle/one/burst (default 15)
//   strip=<a,b>       drop geometry to attribute cost: area (bubble + mask),
//                     route, office
//
// Results are printed to the console as one `BENCH {json}` line per phase.
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:http/http.dart' as http;
import 'package:service_map/models/lat_lng_point.dart';
import 'package:service_map/models/route_config.dart';
import 'package:service_map/services/map/map_controller.dart';
import 'package:service_map/services/map/map_models.dart';
import 'package:service_map/services/map/service_map_view.dart';

@JS('performance.now')
external double _perfNow();

final _params = Uri.base.queryParameters;

Future<void> main() async {
  final t0 = _perfNow();
  WidgetsFlutterBinding.ensureInitialized();
  final svc = _params['svc']!;
  final json = jsonDecode(
    (await http.get(Uri.base.resolve('bench/$svc.json'))).body,
  ) as Map<String, dynamic>;
  final strip = (_params['strip'] ?? '').split(',');
  if (strip.contains('area')) json.remove('service_area_geojson');
  if (strip.contains('route')) json.remove('route_geojson');
  if (strip.contains('office')) json.remove('office');
  final config = RouteConfig.fromJson(json);
  runApp(_BenchApp(config: config, startedAt: t0));
}

class _BenchApp extends StatefulWidget {
  const _BenchApp({required this.config, required this.startedAt});
  final RouteConfig config;
  final double startedAt;

  @override
  State<_BenchApp> createState() => _BenchAppState();
}

class _Phase {
  _Phase(this.name, this.seconds);
  final String name;
  final double seconds;
  final List<double> intervals = [];
  final List<double> build = [];
  final List<double> raster = [];
  final List<double> total = [];
  int hostBuilds = 0;
  int markerUpdates = 0;
}

class _BenchAppState extends State<_BenchApp> {
  final _rand = math.Random(42);
  late List<MapMarkerData> _markers;
  final _markersListenable = ValueNotifier<List<MapMarkerData>>(const []);
  MapController? _map;
  _Phase? _phase;
  double? _lastFrameTs;
  late final double _baseZoom = double.tryParse(_params['zoom'] ?? '') ?? 15;
  late final LatLngPoint _center = widget.config.center!;
  bool _firstFrameLogged = false;
  Timer? _updateTimer;

  late final double _s = widget.config.bounds!.swLat,
      _n = widget.config.bounds!.neLat,
      _w = widget.config.bounds!.swLng,
      _e = widget.config.bounds!.neLng;

  MapMarkerData _synth(int i) {
    // Real-world mix: mostly drivers (seat pill + heading), some passengers,
    // a few carrying the "أنا جاي" badge.
    final driver = i % 3 != 0;
    return MapMarkerData(
      id: 'synth-$i',
      position: MapLatLng(
        _s + (_n - _s) * _rand.nextDouble(),
        _w + (_e - _w) * _rand.nextDouble(),
      ),
      kind: driver ? MapMarkerKind.driver : MapMarkerKind.passengerWaiting,
      title: 'S$i',
      status: 'available',
      subtitle: driver ? '${1 + i % 6}' : null,
      heading: driver ? _rand.nextDouble() * 360 : null,
      badge: i % 10 == 0 ? MarkerBadge.coming : null,
    );
  }

  @override
  void initState() {
    super.initState();
    final n = int.tryParse(_params['n'] ?? '') ?? 0;
    _markers = MarkerList([
      const MapMarkerData(
        id: 'user',
        position: MapLatLng(0, 0),
        kind: MapMarkerKind.user,
      ),
      for (var i = 0; i < n; i++) _synth(i),
    ]);
    // Put the user dot at the service center.
    _markers = MarkerList([
      MapMarkerData(
        id: 'user',
        position: MapLatLng(_center.latitude, _center.longitude),
        kind: MapMarkerKind.user,
      ),
      ..._markers.skip(1),
    ]);
    _markersListenable.value = _markers;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    SchedulerBinding.instance.addPersistentFrameCallback(_onFrame);
  }

  void _onTimings(List<FrameTiming> timings) {
    final p = _phase;
    if (!_firstFrameLogged && timings.isNotEmpty) {
      _firstFrameLogged = true;
      // ignore: avoid_print
      print(
        'BENCH_FIRST_FRAME ${jsonEncode({'sinceNavigationMs': _perfNow().round(), 'sinceMainMs': (_perfNow() - widget.startedAt).round()})}',
      );
    }
    if (p == null) return;
    for (final t in timings) {
      p.build.add(t.buildDuration.inMicroseconds / 1000);
      p.raster.add(t.rasterDuration.inMicroseconds / 1000);
      p.total.add(t.totalSpan.inMicroseconds / 1000);
    }
  }

  void _onFrame(Duration ts) {
    final now = _perfNow();
    final p = _phase;
    if (p != null && _lastFrameTs != null) p.intervals.add(now - _lastFrameTs!);
    _lastFrameTs = now;
  }

  Future<void> _run() async {
    // Let the initial tiles load before measuring anything.
    await Future<void>.delayed(const Duration(seconds: 4));
    final seq = (_params['seq'] ?? 'idle:5,pan:6,zoom:6').split(',');
    for (final spec in seq) {
      final parts = spec.split(':');
      await _runPhase(_Phase(parts[0], double.parse(parts[1])));
      await Future<void>.delayed(const Duration(milliseconds: 800));
    }
    // ignore: avoid_print
    print('BENCH_DONE');
  }

  Future<void> _runPhase(_Phase p) async {
    await _map!.moveTo(
      MapLatLng(_center.latitude, _center.longitude),
      zoom: _baseZoom,
    );
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    // ignore: avoid_print
    print('BENCH_PHASE_START ${p.name}');
    _lastFrameTs = null;
    _phase = p;
    final start = _perfNow();
    final done = Completer<void>();
    final ms = p.seconds * 1000;

    void tick(Duration _) {
      final t = _perfNow() - start;
      if (t >= ms) {
        done.complete();
        return;
      }
      final phase = 2 * math.pi * t / 5000;
      if (p.name == 'pan') {
        // An ellipse inside the camera constraint: ~ a steady finger pan.
        _map!.moveTo(
          MapLatLng(
            _center.latitude + (_n - _s) * 0.3 * math.sin(phase),
            _center.longitude + (_e - _w) * 0.3 * math.cos(phase) - (_e - _w) * 0.3,
          ),
          zoom: _baseZoom,
        );
      } else if (p.name == 'zoom') {
        _map!.moveTo(
          MapLatLng(_center.latitude, _center.longitude),
          zoom: 15.5 - 2.5 * math.cos(phase),
        );
      }
      SchedulerBinding.instance.scheduleFrameCallback(tick);
      SchedulerBinding.instance.scheduleFrame();
    }

    if (p.name == 'pan' || p.name == 'zoom') {
      SchedulerBinding.instance.scheduleFrameCallback(tick);
      SchedulerBinding.instance.scheduleFrame();
    } else {
      if (p.name == 'one' && _markers.length > 1) {
        _updateTimer = Timer.periodic(
          const Duration(seconds: 1),
          (_) => _moveOne(p),
        );
      } else if (p.name == 'burst' && _markers.length > 1) {
        // 50 keyed updates spread over 250 ms, every second.
        _updateTimer = Timer.periodic(const Duration(seconds: 1), (_) {
          for (var k = 0; k < 50; k++) {
            Timer(Duration(milliseconds: 5 * k), () => _moveOne(p));
          }
        });
      }
      Timer(Duration(milliseconds: ms.round()), done.complete);
    }
    await done.future;
    _updateTimer?.cancel();
    _phase = null;
    _report(p);
  }

  void _moveOne(_Phase p) {
    final i = 1 + _rand.nextInt(_markers.length - 1);
    final next = [..._markers];
    final old = next[i];
    next[i] = MapMarkerData(
      id: old.id,
      position: MapLatLng(
        old.position.latitude + (_rand.nextDouble() - 0.5) * 0.0004,
        old.position.longitude + (_rand.nextDouble() - 0.5) * 0.0004,
      ),
      kind: old.kind,
      title: old.title,
      status: old.status,
      subtitle: old.subtitle,
      heading: old.heading,
      badge: old.badge,
    );
    p.markerUpdates++;
    _markersListenable.value = _markers = MarkerList(next);
  }

  static Map<String, num> _stats(List<double> v) {
    if (v.isEmpty) return {'n': 0};
    final s = [...v]..sort();
    double q(double f) => s[math.min(s.length - 1, (f * s.length).floor())];
    final avg = v.reduce((a, b) => a + b) / v.length;
    return {
      'n': v.length,
      'avg': double.parse(avg.toStringAsFixed(2)),
      'p50': double.parse(q(0.5).toStringAsFixed(2)),
      'p90': double.parse(q(0.9).toStringAsFixed(2)),
      'p99': double.parse(q(0.99).toStringAsFixed(2)),
      'max': double.parse(s.last.toStringAsFixed(2)),
    };
  }

  void _report(_Phase p) {
    final over = p.intervals.where((i) => i > 20).length;
    // ignore: avoid_print
    print(
      'BENCH ${jsonEncode({
        'phase': p.name,
        'seconds': p.seconds,
        'markers': _markers.length - 1,
        'frames': p.intervals.length,
        'fps': double.parse((p.intervals.length / p.seconds).toStringAsFixed(1)),
        'jankFramesOver20ms': over,
        'interval': _stats(p.intervals),
        'build': _stats(p.build),
        'raster': _stats(p.raster),
        'hostBuilds': p.hostBuilds,
        'markerUpdates': p.markerUpdates,
      })}',
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: ValueListenableBuilder<List<MapMarkerData>>(
          valueListenable: _markersListenable,
          builder: (context, markers, _) {
            _phase?.hostBuilds++;
            return ServiceMapView(
              markers: markers,
              routeConfig: widget.config,
              onCreated: (c) {
                if (_map != null) return;
                _map = c;
                _run();
              },
            );
          },
        ),
      ),
    );
  }
}
