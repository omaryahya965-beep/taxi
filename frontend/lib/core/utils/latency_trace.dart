import 'package:flutter/foundation.dart' show kReleaseMode;

/// DEBUG/PROFILE ONLY: correlated timing of explicit actions ("ابدأ السيرفس",
/// "إنهاء السيرفس", "أنا هون", "إلغاء"). Enabled only with
/// `--dart-define=DEV_LATENCY_LOGS=true` (and never in a release build); with
/// it off every call is a no-op, so there is no production behaviour.
///
/// The acting client stamps tap / gps / request-send / response; the same
/// action id rides the request header (`X-Action-Id`, echoed by the backend
/// into its own `[LATENCY]` lines and into the realtime event), so the
/// *receiving* client logs ws-recv / state-applied / frame under the same id.
/// Stamps are absolute epoch milliseconds: on one machine, lines from the
/// browsers and Django can be compared directly.
const bool _flag = bool.fromEnvironment('DEV_LATENCY_LOGS');

bool get latencyLogsEnabled => !kReleaseMode && _flag;

class LatencyTrace {
  LatencyTrace._();

  static String? _id;
  static int _t0 = 0;

  /// Id to send as `X-Action-Id` on the next request (null when disabled).
  static String? get currentId => latencyLogsEnabled ? _id : null;

  static void begin(String action) {
    if (!latencyLogsEnabled) return;
    _t0 = DateTime.now().millisecondsSinceEpoch;
    _id = '$action-${_t0 % 100000000}';
    mark('tap', id: _id);
  }

  static void mark(String step, {String? id}) {
    if (!latencyLogsEnabled) return;
    final at = DateTime.now().millisecondsSinceEpoch;
    final label = id ?? _id;
    if (label == null) return;
    final since = id == null || id == _id ? ' +${at - _t0}ms' : '';
    // ignore: avoid_print
    print('[LATENCY][$label] $step at=$at$since');
  }

  /// Cold-start stage stamp outside any action (screen open, permission, GPS
  /// warm-up), same epoch-ms scale as [mark].
  static void stage(String step) {
    if (!latencyLogsEnabled) return;
    // ignore: avoid_print
    print('[LATENCY][startup] $step at=${DateTime.now().millisecondsSinceEpoch}');
  }

  static void end() {
    if (!latencyLogsEnabled) return;
    _id = null;
  }
}
