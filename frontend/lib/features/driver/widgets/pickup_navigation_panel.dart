import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/app_exception.dart';
import '../../../core/theme/design_tokens.dart';
import '../../../core/utils/navigation_format.dart';
import '../../../core/utils/validators.dart';
import '../../../providers/driver_provider.dart';
import '../../../providers/pickup_navigation_provider.dart';

/// Pickup navigation summary inside the driver cockpit: distance, ETA and the
/// "تم الالتقاط" action. Rebuilds only on navigation / busy changes.
class PickupNavigationPanel extends ConsumerWidget {
  const PickupNavigationPanel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final nav = ref.watch(pickupNavigationProvider);
    final target = nav.target;
    if (target == null) return const SizedBox.shrink();
    final busy = ref.watch(driverControllerProvider.select((s) => s.busyRequestIds.contains(target.requestId)));

    final route = nav.route;
    final String distanceText;
    final String etaText;
    if (route != null) {
      distanceText = 'الراكب على بعد ${NavigationFormat.distance(route.distanceM)}';
      etaText = NavigationFormat.eta(route.durationS);
    } else {
      final gps = ref.read(driverControllerProvider).liveGps;
      distanceText = gps == null
          ? 'جاري تحديد مسار الوصول...'
          : 'الراكب على بعد ${NavigationFormat.distance(GeoUtils.distanceMeters(
              fromLat: gps.latitude,
              fromLng: gps.longitude,
              toLat: target.destination.latitude,
              toLng: target.destination.longitude,
            ))} (خط مباشر)';
      etaText = nav.loading ? 'جاري حساب الوقت...' : '';
    }

    return Container(
      key: const ValueKey('pickup-navigation-panel'),
      margin: const EdgeInsets.only(bottom: AppDesignTokens.space12),
      padding: const EdgeInsets.all(AppDesignTokens.space12),
      decoration: BoxDecoration(
        color: const Color(0xFFEFF6FF),
        borderRadius: AppDesignTokens.br16,
        border: Border.all(color: const Color(0xFFBFDBFE)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.navigation_rounded, color: Color(0xFF2563EB), size: 22),
              const SizedBox(width: AppDesignTokens.space8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      distanceText,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: AppDesignTokens.textPrimary,
                      ),
                    ),
                    if (etaText.isNotEmpty)
                      Text(
                        etaText,
                        style: const TextStyle(fontSize: 13, color: AppDesignTokens.textSecondary),
                      ),
                  ],
                ),
              ),
              if (nav.loading)
                const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            ],
          ),
          if (nav.routingFailed)
            const Padding(
              padding: EdgeInsets.only(top: AppDesignTokens.space6),
              child: Text(
                'تعذر تحديث مسار الوصول',
                key: ValueKey('routing-failed'),
                style: TextStyle(fontSize: 12, color: AppDesignTokens.waiting, fontWeight: FontWeight.w600),
              ),
            ),
          const SizedBox(height: AppDesignTokens.space12),
          SizedBox(
            height: AppDesignTokens.secondaryButtonHeight,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppDesignTokens.acknowledged,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(borderRadius: AppDesignTokens.br16),
              ),
              icon: busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.check_circle_rounded, size: 20),
              label: const Text('تم الالتقاط', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
              onPressed: busy
                  ? null
                  : () async {
                      try {
                        await ref.read(driverControllerProvider.notifier).pickupPassenger(target.requestId);
                      } catch (e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(e is AppException ? e.message : 'فشل تسجيل الالتقاط'),
                              backgroundColor: AppDesignTokens.error,
                            ),
                          );
                        }
                      }
                    },
            ),
          ),
        ],
      ),
    );
  }
}
