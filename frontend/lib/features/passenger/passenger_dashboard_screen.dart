import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants/app_strings.dart';
import '../../core/errors/app_exception.dart';
import '../../core/routing/app_router.dart';
import '../../core/theme/design_tokens.dart';
import '../../core/utils/geo_utils.dart';
import '../../core/utils/validators.dart';
import '../../models/enums.dart';
import '../../models/profile.dart';
import '../../core/utils/navigation_format.dart';
import '../../providers/map_lines_provider.dart';
import '../../providers/map_provider.dart';
import '../../providers/passenger_eta_provider.dart';
import '../../providers/passenger_provider.dart';
import '../../providers/service_provider.dart';
import '../../services/map/map_camera.dart';
import '../../services/map/map_controller.dart';
import '../../services/map/map_models.dart';
import '../../services/map/map_zoom_controls.dart';
import '../../services/map/service_map_view.dart';
import 'widgets/waiting_timer_text.dart';

class PassengerDashboardScreen extends ConsumerStatefulWidget {
  const PassengerDashboardScreen({super.key});

  @override
  ConsumerState<PassengerDashboardScreen> createState() =>
      _PassengerDashboardScreenState();
}

class _PassengerDashboardScreenState
    extends ConsumerState<PassengerDashboardScreen> {
  MapController? _map;
  PassengerController? _controller;

  @override
  void initState() {
    super.initState();
    _controller = ref.read(passengerControllerProvider.notifier);
  }

  @override
  void dispose() {
    unawaited(_controller?.leaveScreen());
    super.dispose();
  }

  Future<void> _centerOnMyLocation() async {
    await ref.read(passengerControllerProvider.notifier).requestPermission();
    if (!mounted) return;
    final session = ref.read(passengerControllerProvider);
    final gps = session.userLocation;
    final routeConfig = ref.read(routeConfigProvider).valueOrNull;

    if (gps != null) {
      final here = MapLatLng(gps.latitude, gps.longitude);
      await _map?.recenter(here, zoom: MapCamera.locationZoom);
    } else if (routeConfig?.bounds != null) {
      final b = routeConfig!.bounds!;
      await _map?.fitBounds(
        MapLatLng(b.swLat, b.swLng),
        MapLatLng(b.neLat, b.neLng),
        padding: routeConfig.mapPaddingPixels,
      );
    }
  }

  void _openDriver(MapMarkerData marker) {
    if (marker.kind != MapMarkerKind.driver) return;
    final passenger = ref.read(passengerControllerProvider);
    Driver? found;
    for (final d in passenger.nearbyDrivers) {
      if (d.id == marker.id) found = d;
    }
    if (found == null) return;
    final origin = passenger.mapOrigin;
    final distance = found.latitude == null || found.longitude == null || origin == null
        ? null
        : GeoUtils.formatDistance(
            GeoUtils.distanceMeters(
              fromLat: origin.latitude,
              fromLng: origin.longitude,
              toLat: found.latitude!,
              toLng: found.longitude!,
            ),
          );

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return Center(
          child: ConstrainedBox(
            constraints:
                const BoxConstraints(maxWidth: AppDesignTokens.maxCardWidth),
            child: Container(
              margin: const EdgeInsets.all(AppDesignTokens.space16),
              padding: const EdgeInsets.all(AppDesignTokens.space20),
              decoration: AppDesignTokens.cardDecoration(
                borderRadius: AppDesignTokens.br24,
                shadows: AppDesignTokens.floatingShadow,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        found!.vehicleNumber,
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          color: AppDesignTokens.textPrimary,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppDesignTokens.space12,
                          vertical: AppDesignTokens.space4,
                        ),
                        decoration: BoxDecoration(
                          color: AppDesignTokens.acknowledgedBg,
                          borderRadius: AppDesignTokens.br12,
                        ),
                        child: Text(
                          statusLabel(found.status),
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: AppDesignTokens.acknowledged,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppDesignTokens.space16),
                  Row(
                    children: [
                      const Icon(Icons.airline_seat_recline_normal_rounded,
                          size: 18, color: AppDesignTokens.textSecondary),
                      const SizedBox(width: AppDesignTokens.space8),
                      Text(
                        'المقاعد الشاغرة: ${found.availableSeats}',
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: AppDesignTokens.textPrimary,
                        ),
                      ),
                    ],
                  ),
                  if (distance != null) ...[
                    const SizedBox(height: AppDesignTokens.space8),
                    Row(
                      children: [
                        const Icon(Icons.near_me_outlined,
                            size: 18, color: AppDesignTokens.textSecondary),
                        const SizedBox(width: AppDesignTokens.space8),
                        Text(
                          'المسافة التقريبية: $distance',
                          style: const TextStyle(
                            fontSize: 14,
                            color: AppDesignTokens.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: AppDesignTokens.space8),
                  Row(
                    children: [
                      const Icon(Icons.access_time_rounded,
                          size: 18, color: AppDesignTokens.textSecondary),
                      const SizedBox(width: AppDesignTokens.space8),
                      Text(
                        'آخر ظهور: ${_fmt(found.lastSeen)}',
                        style: const TextStyle(
                          fontSize: 14,
                          color: AppDesignTokens.textSecondary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppDesignTokens.space16),
                  const Text(
                    'موقع السيرفس يُحدّث تلقائيًا ومباشرة أثناء السير.',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppDesignTokens.textMuted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  String _fmt(DateTime? t) {
    if (t == null) return '—';
    final l = t.toLocal();
    return '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}';
  }

  Future<void> _onWaitPressed() async {
    HapticFeedback.mediumImpact();
    final passenger = ref.read(passengerControllerProvider);
    try {
      if (passenger.isWaiting) {
        await ref.read(passengerControllerProvider.notifier).cancelWaiting();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('تم إلغاء طلب الانتظار.')),
          );
        }
        return;
      }
      await ref.read(passengerControllerProvider.notifier).waitHere();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'تم تسجيل موقعك. جاري البحث عن أقرب سائق إليك.',
            ),
            backgroundColor: AppDesignTokens.acknowledged,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e is AppException ? e.message : ErrorMessages.generic,
            ),
            backgroundColor: AppDesignTokens.error,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Only what the header and bottom card show: GPS ticks and driver movement
    // do not rebuild them unless a visible value changes.
    final view = ref.watch(passengerControllerProvider.select((s) {
      final nearby = s.nearbyDrivers;
      return (
        direction: s.direction,
        isWaiting: s.isWaiting,
        isAcknowledged: s.isAcknowledged,
        loading: s.loading,
        busy: s.busy,
        waitingSince: s.myRequest?.createdAt,
        nearbyCount: nearby.length,
        totalSeats: nearby.fold<int>(0, (p, d) => p + d.availableSeats),
      );
    }));
    final service = ref.watch(selectedServiceProvider);
    final hasNearby = view.nearbyCount > 0;

    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 1. Fullscreen Geographic Base Map (rebuilds only on marker/route changes)
          Positioned.fill(
            child: Consumer(
              builder: (context, ref, _) {
                final markers = ref.watch(passengerMarkersProvider);
                final routeConfig = ref.watch(routeConfigProvider).valueOrNull;
                final lines = ref.watch(passengerPickupLinesProvider);
                final origin = ref.read(passengerControllerProvider).mapOrigin;
                return ServiceMapView(
                  markers: markers,
                  routeConfig: routeConfig,
                  lines: lines,
                  userLocation: origin == null ? null : MapLatLng(origin.latitude, origin.longitude),
                  onMarkerTap: _openDriver,
                  onCreated: (c) => setState(() => _map = c),
                );
              },
            ),
          ),

          // 2. Top Floating Header (Route, Direction Switcher & Availability)
          Positioned(
            top: MediaQuery.of(context).padding.top + AppDesignTokens.space12,
            left: AppDesignTokens.space16,
            right: AppDesignTokens.space16,
            child: Center(
              child: ConstrainedBox(
                constraints:
                    const BoxConstraints(maxWidth: AppDesignTokens.maxCardWidth),
                child: Material(
                  color: Colors.transparent,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppDesignTokens.space16,
                      vertical: AppDesignTokens.space12,
                    ),
                    decoration: AppDesignTokens.cardDecoration(
                      borderRadius: AppDesignTokens.br20,
                      shadows: AppDesignTokens.floatingShadow,
                    ),
                    child: Row(
                      children: [
                        // Active Driver Availability Indicator
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppDesignTokens.space8,
                            vertical: AppDesignTokens.space4,
                          ),
                          decoration: BoxDecoration(
                            color: hasNearby
                                ? AppDesignTokens.acknowledgedBg
                                : AppDesignTokens.offlineBg,
                            borderRadius: AppDesignTokens.br12,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.directions_bus_rounded,
                                size: 14,
                                color: hasNearby
                                    ? AppDesignTokens.acknowledged
                                    : AppDesignTokens.textSecondary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                hasNearby
                                    ? '${view.totalSeats} مقعد'
                                    : 'لا سيرفس حالياً',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                  color: hasNearby
                                      ? AppDesignTokens.acknowledged
                                      : AppDesignTokens.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: AppDesignTokens.space12),

                        // Route Name and Quick Direction Toggle
                        Expanded(
                          child: InkWell(
                            onTap: () {
                              final next = view.direction == Direction.aToB
                                  ? Direction.bToA
                                  : Direction.aToB;
                              ref
                                  .read(passengerControllerProvider.notifier)
                                  .setDirection(next);
                            },
                            borderRadius: AppDesignTokens.br12,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: AppDesignTokens.space4,
                                vertical: AppDesignTokens.space4,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        view.direction == Direction.aToB
                                            ? '${service?.fromAreaAr ?? "رام الله"} ← ${service?.toAreaAr ?? "الطيرة"}'
                                            : '${service?.toAreaAr ?? "الطيرة"} ← ${service?.fromAreaAr ?? "رام الله"}',
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.bold,
                                          color: AppDesignTokens.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      const Icon(Icons.swap_horiz_rounded,
                                          size: 16,
                                          color: AppDesignTokens.primaryTealDark),
                                    ],
                                  ),
                                  Text(
                                    service?.displayNameAr ?? 'رام الله ↔ خربة الطيرة',
                                    style: const TextStyle(
                                      fontSize: 11,
                                      color: AppDesignTokens.textSecondary,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),

                        // Role switch
                        IconButton(
                          tooltip: 'التبديل إلى سائق',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.person_outline_rounded,
                              color: AppDesignTokens.textSecondary, size: 20),
                          onPressed: () => context.go(AppRoutes.role),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),

          // 3. Floating Map Controls (Recenter + Zoom)
          Positioned(
            left: AppDesignTokens.space16,
            bottom: 220,
            child: FloatingActionButton(
              heroTag: 'passenger-recenter',
              mini: true,
              backgroundColor: AppDesignTokens.surface,
              foregroundColor: AppDesignTokens.primaryTealDark,
              elevation: 4,
              shape: RoundedRectangleBorder(
                borderRadius: AppDesignTokens.br16,
                side: const BorderSide(color: AppDesignTokens.border),
              ),
              onPressed: _centerOnMyLocation,
              child: const Icon(Icons.my_location_rounded, size: 20),
            ),
          ),
          Positioned(
            right: AppDesignTokens.space16,
            bottom: 220,
            child: MapZoomControls(controller: _map),
          ),

          // 4. Bottom Adaptive State Card (Guaranteed Hit Testing via Material)
          Positioned(
            left: AppDesignTokens.space16,
            right: AppDesignTokens.space16,
            bottom: MediaQuery.of(context).padding.bottom +
                AppDesignTokens.space16,
            child: Center(
              child: ConstrainedBox(
                constraints:
                    const BoxConstraints(maxWidth: AppDesignTokens.maxCardWidth),
                child: Material(
                  type: MaterialType.card,
                  elevation: 6,
                  color: AppDesignTokens.surface,
                  borderRadius: AppDesignTokens.br24,
                  child: Container(
                    padding: const EdgeInsets.all(AppDesignTokens.space20),
                    decoration: BoxDecoration(
                      color: AppDesignTokens.surface,
                      borderRadius: AppDesignTokens.br24,
                      border: Border.all(color: AppDesignTokens.border),
                    ),
                    child: _buildBottomCardContent(view.isWaiting, view.isAcknowledged, view.loading || view.busy, view.waitingSince),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomCardContent(
    bool isWaiting,
    bool isAcknowledged,
    bool busy,
    DateTime? waitingSince,
  ) {
    // 1. Acknowledged: Driver in route
    if (isAcknowledged) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: AppDesignTokens.acknowledgedBg,
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.directions_bus_rounded,
                    color: AppDesignTokens.acknowledged, size: 24),
              ),
              const SizedBox(width: AppDesignTokens.space12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: const [
                    Text(
                      'السائق جاي إليك',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: AppDesignTokens.acknowledged,
                      ),
                    ),
                    SizedBox(height: 2),
                    _PassengerEtaLine(),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppDesignTokens.space16),
          SizedBox(
            width: double.infinity,
            height: AppDesignTokens.secondaryButtonHeight,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppDesignTokens.error,
                side: const BorderSide(color: AppDesignTokens.error, width: 1.5),
                shape: RoundedRectangleBorder(
                  borderRadius: AppDesignTokens.br16,
                ),
              ),
              icon: busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.close_rounded, size: 20),
              label: const Text(
                'إلغاء الطلب',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
              ),
              onPressed: busy ? null : _onWaitPressed,
            ),
          ),
        ],
      );
    }

    // 2. Waiting: Active request waiting for driver
    if (isWaiting) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Container(
                    width: 10,
                    height: 10,
                    decoration: const BoxDecoration(
                      color: AppDesignTokens.waiting,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    'جاري البحث عن أقرب سائق...',
                    key: ValueKey('searching-driver'),
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: AppDesignTokens.textPrimary,
                    ),
                  ),
                ],
              ),
              WaitingTimerText(
                since: waitingSince ?? DateTime.now(),
              ),
            ],
          ),
          const SizedBox(height: AppDesignTokens.space8),
          const Align(
            alignment: Alignment.centerRight,
            child: Text(
              'نختار لك أقرب سائق متاح حسب زمن الوصول الفعلي على الطريق.',
              style: TextStyle(
                fontSize: 13,
                color: AppDesignTokens.textSecondary,
              ),
            ),
          ),
          const SizedBox(height: AppDesignTokens.space16),
          SizedBox(
            width: double.infinity,
            height: AppDesignTokens.secondaryButtonHeight,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppDesignTokens.error,
                side: const BorderSide(color: AppDesignTokens.error, width: 1.5),
                shape: RoundedRectangleBorder(
                  borderRadius: AppDesignTokens.br16,
                ),
              ),
              icon: busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.close_rounded, size: 20),
              label: const Text(
                'إلغاء الانتظار',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
              ),
              onPressed: busy ? null : _onWaitPressed,
            ),
          ),
        ],
      );
    }

    // 3. Idle: Ready to wait
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: AppDesignTokens.primaryLight,
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.hail_rounded,
                color: AppDesignTokens.primaryTealDark,
                size: 20,
              ),
            ),
            const SizedBox(width: AppDesignTokens.space12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: const [
                  Text(
                    'جاهز للسيرفس؟',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: AppDesignTokens.textPrimary,
                    ),
                  ),
                  Text(
                    'اضغط أدناه لمشاركة موقعك مع السائقين',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppDesignTokens.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: AppDesignTokens.space16),
        SizedBox(
          height: AppDesignTokens.primaryCtaHeight,
          child: ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppDesignTokens.primaryAccent,
              foregroundColor: Colors.white,
              elevation: 2,
              shape: RoundedRectangleBorder(
                borderRadius: AppDesignTokens.br16,
              ),
            ),
            icon: busy
                ? const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white),
                  )
                : const Icon(Icons.hail_rounded, size: 24),
            label: const Text(
              'أنا هون (بستنى سيرفس)',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w800,
              ),
            ),
            onPressed: busy ? null : _onWaitPressed,
          ),
        ),
      ],
    );
  }
}


/// Distance / ETA of the acknowledging driver; rebuilds only on ETA changes.
class _PassengerEtaLine extends ConsumerWidget {
  const _PassengerEtaLine();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final eta = ref.watch(passengerEtaProvider);
    final route = eta.route;
    final String text;
    if (route != null) {
      text = 'على بعد ${NavigationFormat.distance(route.distanceM)} · ${NavigationFormat.eta(route.durationS)}';
    } else if (eta.failed) {
      text = 'تعذر تحديث مسار الوصول';
    } else {
      text = 'قبِل السائق طلبك وهو متوجه لموقعك الآن';
    }
    return Text(
      text,
      key: const ValueKey('passenger-eta'),
      style: const TextStyle(fontSize: 12, color: AppDesignTokens.textSecondary),
    );
  }
}
