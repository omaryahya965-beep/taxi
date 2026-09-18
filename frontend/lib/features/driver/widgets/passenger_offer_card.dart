import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/theme/design_tokens.dart';
import '../../../core/utils/navigation_format.dart';
import '../../../models/driver_offer.dart';

/// The passenger dispatch has assigned to this driver, and only this driver.
///
/// Shown instead of a claim button on every waiting passenger: while this card
/// is up the passenger in it is held for this driver, and no other driver can
/// take them. The countdown is informational — the server refuses a late
/// acceptance regardless of what the card still shows.
class PassengerOfferCard extends StatefulWidget {
  const PassengerOfferCard({
    super.key,
    required this.offer,
    required this.onAccept,
    required this.onDecline,
    this.busy = false,
  });

  final DriverOffer offer;
  final Future<void> Function() onAccept;
  final Future<void> Function() onDecline;

  /// An accept/decline call is in flight: both actions are disabled so a
  /// double tap cannot send the request twice.
  final bool busy;

  @override
  State<PassengerOfferCard> createState() => _PassengerOfferCardState();
}

class _PassengerOfferCardState extends State<PassengerOfferCard> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final offer = widget.offer;
    final seconds = offer.remaining.inSeconds;
    final eta = offer.etaSeconds;
    final distance = offer.distanceMeters;

    return Card(
      key: const ValueKey('passenger-offer-card'),
      elevation: 6,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppDesignTokens.radius16)),
      child: Padding(
        padding: const EdgeInsets.all(AppDesignTokens.space16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.person_pin_circle_rounded, color: Color(0xFF0F766E)),
                const SizedBox(width: AppDesignTokens.space8),
                const Expanded(
                  child: Text(
                    'راكب قريب منك',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                  ),
                ),
                if (seconds > 0)
                  Text(
                    '$seconds ث',
                    key: const ValueKey('offer-countdown'),
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: seconds <= 5 ? Colors.red.shade700 : Colors.black54,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: AppDesignTokens.space6),
            // Wrap, not Row: a long ETA plus a long distance ("حوالي 15 دقيقة"
            // + "12.5 كم") overflows a fixed Row on a narrow phone width, and
            // that RenderFlex overflow is what cascades into the secondary
            // RenderBox / hit-test assertions. Wrapping reflows instead.
            Wrap(
              spacing: AppDesignTokens.space16,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (eta != null)
                  _OfferMetric(
                    icon: Icons.schedule_rounded,
                    label: NavigationFormat.eta(eta.toDouble()),
                  ),
                if (distance != null)
                  _OfferMetric(
                    icon: Icons.straighten_rounded,
                    label: NavigationFormat.distance(distance.toDouble()),
                  ),
              ],
            ),
            const SizedBox(height: AppDesignTokens.space16),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    key: const ValueKey('offer-accept'),
                    onPressed: widget.busy ? null : () => unawaited(widget.onAccept()),
                    icon: const Icon(Icons.directions_car_filled_rounded),
                    label: const Text('أنا جاي'),
                  ),
                ),
                const SizedBox(width: AppDesignTokens.space8),
                Expanded(
                  child: OutlinedButton(
                    key: const ValueKey('offer-decline'),
                    // The app-wide OutlinedButton theme sets
                    // `minimumSize: Size.fromHeight(...)`, i.e. width:
                    // double.infinity, meant for buttons that already sit in
                    // a width-bounding parent (a full-width SizedBox). As a
                    // bare Row child (no Expanded) that reached the render
                    // tree as literally infinite width and crashed layout.
                    // Expanded now gives this a tight width, but the
                    // minimumSize is pinned to 0 width here too so this
                    // button can never re-acquire an infinite intrinsic size
                    // if the surrounding layout changes later.
                    style: OutlinedButton.styleFrom(
                      minimumSize: Size(0, AppDesignTokens.secondaryButtonHeight),
                    ),
                    onPressed: widget.busy ? null : () => unawaited(widget.onDecline()),
                    child: const Text('تخطي'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// One ETA/distance metric. Sized to its own content so it can reflow inside
/// a [Wrap] rather than forcing a fixed-width row that overflows.
class _OfferMetric extends StatelessWidget {
  const _OfferMetric({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: Colors.black54),
        const SizedBox(width: 4),
        Text(label, style: const TextStyle(fontSize: 15)),
      ],
    );
  }
}
