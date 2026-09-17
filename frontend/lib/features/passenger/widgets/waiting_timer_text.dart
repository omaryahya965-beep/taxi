import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/utils/geo_utils.dart';

/// Isolated timer widget that periodically ticks every second.
/// Only this widget repaints, preventing rebuild storms across the dashboard and map.
class WaitingTimerText extends StatefulWidget {
  const WaitingTimerText({
    super.key,
    required this.since,
    this.style,
  });

  final DateTime since;
  final TextStyle? style;

  @override
  State<WaitingTimerText> createState() => _WaitingTimerTextState();
}

class _WaitingTimerTextState extends State<WaitingTimerText> {
  Timer? _ticker;
  late String _formatted;

  @override
  void initState() {
    super.initState();
    _formatted = GeoUtils.formatWaiting(widget.since);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {
        _formatted = GeoUtils.formatWaiting(widget.since);
      });
    });
  }

  @override
  void didUpdateWidget(WaitingTimerText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.since != widget.since) {
      _formatted = GeoUtils.formatWaiting(widget.since);
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: Text(
        _formatted,
        style: widget.style ??
            const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.bold,
              color: Color(0xFFD97706),
            ),
      ),
    );
  }
}
