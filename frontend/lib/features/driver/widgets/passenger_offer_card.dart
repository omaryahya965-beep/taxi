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
            Row(
              children: [
                if (eta != null) ...[
                  const Icon(Icons.schedule_rounded, size: 16, color: Colors.black54),
                  const SizedBox(width: 4),
                  Text(NavigationFormat.eta(eta.toDouble()), style: const TextStyle(fontSize: 15)),
                  const SizedBox(width: AppDesignTokens.space16),
                ],
                if (distance != null) ...[
                  const Icon(Icons.straighten_rounded, size: 16, color: Colors.black54),
                  const SizedBox(width: 4),
                  Text(NavigationFormat.distance(distance.toDouble()), style: const TextStyle(fontSize: 15)),
                ],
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
                OutlinedButton(
                  key: const ValueKey('offer-decline'),
                  onPressed: widget.busy ? null : () => unawaited(widget.onDecline()),
                  child: const Text('تخطي'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
