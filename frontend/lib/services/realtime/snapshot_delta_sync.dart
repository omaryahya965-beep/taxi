import 'dart:async';


import 'package:flutter/scheduler.dart';

import 'realtime_ws_client.dart';
import '../../core/utils/dev_log.dart';
import '../../core/utils/latency_trace.dart';

/// Initial snapshot + realtime deltas for one subscription topic.
///
/// Every `subscribed` frame (first connect, reconnect, re-subscribe after a
/// revoke) triggers one authoritative REST snapshot. Events that arrive while
/// the snapshot is loading are buffered and replayed on top of it, so nothing
/// is lost and nothing stale wins.
class SnapshotDeltaSync {
  SnapshotDeltaSync({
    required this.client,
    required this.subscription,
    required this.loadSnapshot,
    required this.applyEvent,
    required this.emit,
    this.onUnavailable,
    this.onError,
    this.onStatus,
  });

  final RealtimeWebSocketClient client;
  final RealtimeSubscription subscription;

  /// Replace local state with the server snapshot.
  final Future<void> Function() loadSnapshot;

  /// Apply one event; return true when state changed.
  final bool Function(RealtimeMessage message) applyEvent;

  final void Function() emit;

  /// Subscription denied/revoked: local state for the topic is no longer valid.
  final void Function(RealtimeMessage message)? onUnavailable;
  final void Function(Object error)? onError;
  final void Function(RealtimeConnectionStatus status)? onStatus;

  StreamSubscription<RealtimeMessage>? _messagesSub;
  StreamSubscription<RealtimeConnectionStatus>? _statusSub;
  final List<RealtimeMessage> _buffer = [];
  bool _loading = false;
  bool _resyncAgain = false;
  bool _active = false;

  /// Number of snapshots loaded (for diagnostics and tests).
  int snapshotCount = 0;

  void start() {
    if (_active) return;
    _active = true;
    _messagesSub = client.messages.listen(_onMessage);
    _statusSub = client.statuses.listen((s) => onStatus?.call(s));
    client.subscribe(subscription);
  }

  /// Ask the server again (e.g. the driver just started service).
  void resubscribe() {
    if (!_active) return;
    client.subscribe(subscription);
  }

  Future<void> stop({bool unsubscribe = true}) async {
    if (!_active) return;
    _active = false;
    // Synchronous part first: a new sync for the same topic may start right away.
    final messagesSub = _messagesSub;
    final statusSub = _statusSub;
    _messagesSub = null;
    _statusSub = null;
    _buffer.clear();
    if (unsubscribe) client.unsubscribe(subscription.topic);
    await messagesSub?.cancel();
    await statusSub?.cancel();
  }

  void _onMessage(RealtimeMessage message) {
    if (!_active || message.topic != subscription.topic) return;
    switch (message.type) {
      case 'subscribed':
        unawaited(_resync());
      case 'subscription_denied':
      case 'subscription_revoked':
        _buffer.clear();
        onUnavailable?.call(message);
      case 'unsubscribed':
        break;
      default:
        if (_loading) {
          _buffer.add(message);
        } else {
          final traceId = latencyLogsEnabled ? message.raw['action_id'] as String? : null;
          if (traceId != null) LatencyTrace.mark('ws-recv ${message.type}', id: traceId);
          final changed = applyEvent(message);
          if (traceId != null) LatencyTrace.mark('keyed-store-updated changed=$changed', id: traceId);
          if (changed) {
            emit();
            if (traceId != null) {
              LatencyTrace.mark('emitted', id: traceId);
              SchedulerBinding.instance.addPostFrameCallback(
                (_) => LatencyTrace.mark('frame-rendered', id: traceId),
              );
              SchedulerBinding.instance.scheduleFrame();
            }
          }
        }
    }
  }

  Future<void> _resync() async {
    if (_loading) {
      _resyncAgain = true;
      return;
    }
    _loading = true;
    try {
      do {
        _resyncAgain = false;
        _buffer.clear();
        try {
          await loadSnapshot();
          snapshotCount++;
        } catch (e) {
          devLog('[REALTIME] snapshot for ${subscription.topic} failed: $e');
          onError?.call(e);
        }
        if (!_active) return;
        for (final message in List<RealtimeMessage>.from(_buffer)) {
          applyEvent(message);
        }
        _buffer.clear();
      } while (_resyncAgain && _active);
      emit();
    } finally {
      _loading = false;
    }
  }
}
