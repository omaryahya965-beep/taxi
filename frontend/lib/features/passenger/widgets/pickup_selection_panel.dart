import 'package:flutter/material.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/theme/design_tokens.dart';

/// The bottom panel shown while the passenger is choosing/confirming their
/// exact pickup point (step 2 of "أنا هون", before any request exists).
///
/// Kept deliberately simple for non-technical users: one instruction, one
/// optional warning line, and two actions.
class PickupSelectionPanel extends StatelessWidget {
  const PickupSelectionPanel({
    super.key,
    required this.gpsAvailable,
    required this.outOfRange,
    required this.busy,
    required this.onUseCurrentLocation,
    required this.onConfirm,
    required this.onCancel,
  });

  /// False when GPS permission was denied or no fix could be obtained, so the
  /// selection was seeded from the service's own map center instead.
  final bool gpsAvailable;

  /// True right after a tap/drag was rejected for landing outside the
  /// service area.
  final bool outOfRange;

  /// Confirming or re-fetching GPS is in flight: actions are disabled.
  final bool busy;

  final VoidCallback onUseCurrentLocation;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    AppStrings.choosePickupTitle,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      color: AppDesignTokens.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    AppStrings.choosePickupHint,
                    style: TextStyle(fontSize: 12, color: AppDesignTokens.textSecondary),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: AppStrings.cancelPickupSelection,
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.close_rounded, color: AppDesignTokens.textSecondary),
              onPressed: busy ? null : onCancel,
            ),
          ],
        ),
        if (!gpsAvailable) ...[
          const SizedBox(height: AppDesignTokens.space8),
          _Notice(
            icon: Icons.location_off_rounded,
            text: AppStrings.pickupGpsUnavailable,
            color: AppDesignTokens.textSecondary,
            background: AppDesignTokens.offlineBg,
          ),
        ],
        if (outOfRange) ...[
          const SizedBox(height: AppDesignTokens.space8),
          _Notice(
            icon: Icons.error_outline_rounded,
            text: ErrorMessages.outsideServiceArea,
            color: AppDesignTokens.error,
            background: AppDesignTokens.errorBg,
          ),
        ],
        const SizedBox(height: AppDesignTokens.space16),
        Row(
          children: [
            Expanded(
              child: SizedBox(
                height: AppDesignTokens.secondaryButtonHeight,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppDesignTokens.primaryTealDark,
                    side: const BorderSide(color: AppDesignTokens.border, width: 1.5),
                    shape: RoundedRectangleBorder(borderRadius: AppDesignTokens.br16),
                  ),
                  icon: const Icon(Icons.my_location_rounded, size: 18),
                  label: const Text(
                    AppStrings.useCurrentLocation,
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onPressed: busy ? null : onUseCurrentLocation,
                ),
              ),
            ),
            const SizedBox(width: AppDesignTokens.space12),
            Expanded(
              child: SizedBox(
                height: AppDesignTokens.secondaryButtonHeight,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppDesignTokens.waiting,
                    foregroundColor: Colors.white,
                    elevation: 2,
                    shape: RoundedRectangleBorder(borderRadius: AppDesignTokens.br16),
                  ),
                  icon: busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Icon(Icons.check_rounded, size: 18),
                  label: const Text(
                    AppStrings.confirmPickup,
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  // Disabled while out of range: a rejected point can never
                  // be submitted from here (the server would refuse it too).
                  onPressed: busy || outOfRange ? null : onConfirm,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    required this.icon,
    required this.text,
    required this.color,
    required this.background,
  });

  final IconData icon;
  final String text;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: AppDesignTokens.space12, vertical: AppDesignTokens.space8),
      decoration: BoxDecoration(color: background, borderRadius: AppDesignTokens.br12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: AppDesignTokens.space8),
          Expanded(
            child: Text(text, style: TextStyle(fontSize: 12, color: color, fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    );
  }
}
