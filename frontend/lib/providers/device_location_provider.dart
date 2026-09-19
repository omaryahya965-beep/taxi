import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/utils/dev_log.dart';
import '../core/utils/latency_trace.dart';
import '../core/utils/validators.dart';
import '../models/profile.dart';
import '../services/location_service.dart';
import 'auth_provider.dart';

/// The physical device location for this app session: latest valid fix, when
/// it was taken, whether it is still usable, and the one OS location stream.
///
/// This is DEVICE state, deliberately independent of the selected service:
/// picking, clearing or re-picking a line (or leaving a dashboard) never
/// destroys the fix or the stream, because a physical position does not
/// become invalid because the user chose another route. The driver and
/// passenger controllers only *consume* it. It is stopped and cleared when the
/// user signs out (or the provider is disposed) -- see [deviceLocationProvider].
///
/// No fake/default coordinate ever enters here: a fix is either a real
/// `LocationService` result (last-known within the freshness window, a fresh
/// read, or a stream event) or absent.
class DeviceLocationSession {
  DeviceLocationSession(this._location);

  final LocationService _location;

  /// Same freshness rule as LocationService's last-known position.
  static const maxFixAge = Duration(minutes: 2);

  LatLngPoint? _fix;
  DateTime? _fixAt;
  Timer? _staleTimer;
  Future<LatLngPoint>? _acquiring;
  StreamSubscription<LatLngPoint>? _watchSub;
  bool _disposed = false;

  final _fixes = StreamController<LatLngPoint>.broadcast();

  /// True while a valid fix within [maxFixAge] exists.
  final ValueNotifier<bool> ready = ValueNotifier<bool>(false);

  /// The last attempt to get a fix failed and no usable fix exists.
  final ValueNotifier<bool> failed = ValueNotifier<bool>(false);

  /// Every fix as it arrives (stream events and one-shot reads).
  Stream<LatLngPoint> get fixes => _fixes.stream;

  bool get watching => _watchSub != null;
  LocationService get service => _location;

  LatLngPoint? get freshFix {
    final at = _fixAt;
    if (_fix == null || at == null) return null;
    return DateTime.now().difference(at) <= maxFixAge ? _fix : null;
  }

  /// The latest fix regardless of age (only for display, never for sending).
  LatLngPoint? get lastFix => _fix;

  void _remember(LatLngPoint p, {required String source}) {
    _fix = p;
    _fixAt = DateTime.now();
    if (_disposed) return;
    _staleTimer?.cancel();
    _staleTimer = Timer(maxFixAge, _onStale);
    if (!ready.value || failed.value) {
      LatencyTrace.stage('gps-ready');
      devLog('[GPS-LIFECYCLE] fix-ready source=$source');
    }
    failed.value = false;
    ready.value = true;
    if (!_fixes.isClosed) _fixes.add(p);
  }

  void _onStale() {
    if (_disposed) return;
    devLog('[GPS-LIFECYCLE] fix-stale');
    ready.value = false;
    // Refresh in the background (one request). While the OS stream is running
    // it normally re-stamps the fix on movement; this covers a still device.
    unawaited(acquire().then<void>((_) {}, onError: (Object _) {}));
  }

  /// One shared in-flight OS fix request for everybody.
  Future<LatLngPoint> acquire() {
    return _acquiring ??= _location.getCurrent().then((p) {
      _remember(p, source: 'fresh');
      return p;
    }, onError: (Object e, StackTrace st) {
      if (!_disposed && freshFix == null) {
        ready.value = false;
        failed.value = true;
      }
      Error.throwWithStackTrace(e, st);
    }).whenComplete(() => _acquiring = null);
  }

  /// Warm the session: the OS's cached position (instant, only within the
  /// freshness window) plus one fresh fix requested at the same time. A no-op
  /// when a usable fix already exists.
  Future<void> prepare() async {
    if (freshFix != null) {
      devLog('[GPS-LIFECYCLE] fix-preserved age=${DateTime.now().difference(_fixAt!).inMilliseconds}ms');
      if (!ready.value) ready.value = true;
      return;
    }
    final fresh = acquire().then<void>((_) {
      LatencyTrace.stage('fresh-fix');
    }, onError: (Object _) {});
    final cached = await _location.getLastKnownFresh();
    if (cached != null && !_disposed && freshFix == null) {
      LatencyTrace.stage('last-known-fix');
      _remember(cached, source: 'last-known');
    }
    await fresh;
  }

  /// Start the single OS stream if it is not already running.
  void ensureWatch({required int intervalSeconds, required double distanceFilter}) {
    if (_disposed) return;
    // One stream per session; whoever starts it first sets its filter (the
    // driver and passenger roles are never live at once).
    if (_watchSub != null) return;
    devLog('[GPS-LIFECYCLE] watch-start distanceFilter=$distanceFilter');
    _watchSub = _location
        .watch(intervalSeconds: intervalSeconds, distanceFilter: distanceFilter)
        .listen(
      (p) {
        if (!Validators.isValidLatLng(p.latitude, p.longitude)) return;
        _remember(p, source: 'stream');
      },
      onError: (Object _) {},
    );
  }

  Future<void> stopWatch({String reason = ''}) async {
    if (_watchSub == null) return;
    devLog('[GPS-LIFECYCLE] watch-stop reason=$reason');
    final sub = _watchSub;
    _watchSub = null;
    await sub?.cancel();
    await _location.stop();
  }

  /// Sign-out: stop the stream and forget the position.
  Future<void> reset({String reason = ''}) async {
    devLog('[GPS-LIFECYCLE] fix-cleared reason=$reason');
    await stopWatch(reason: reason);
    _staleTimer?.cancel();
    _fix = null;
    _fixAt = null;
    ready.value = false;
    failed.value = false;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _staleTimer?.cancel();
    final sub = _watchSub;
    _watchSub = null;
    unawaited(sub?.cancel());
    unawaited(_location.stop());
    await _fixes.close();
    ready.dispose();
    failed.dispose();
  }
}

/// One per app session (not per service, not per screen). Cleared and stopped
/// when the user signs out.
final deviceLocationProvider = Provider<DeviceLocationSession>((ref) {
  final session = DeviceLocationSession(ref.read(locationServiceProvider));
  ref.listen<bool>(
    sessionProvider.select((s) => s.user != null),
    (previous, signedIn) {
      if (previous == true && !signedIn) {
        unawaited(session.reset(reason: 'logout'));
      }
    },
  );
  ref.onDispose(() => unawaited(session.dispose()));
  return session;
});
