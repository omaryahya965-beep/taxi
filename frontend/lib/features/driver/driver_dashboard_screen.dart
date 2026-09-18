import 'dart:async';

import 'package:flutter/material.dart';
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
import '../../providers/auth_provider.dart';
import '../../providers/driver_provider.dart';
import '../../providers/map_lines_provider.dart';
import '../../providers/map_provider.dart';
import '../../providers/pickup_navigation_provider.dart';
import '../../providers/service_provider.dart';
import '../../services/location_service.dart';
import '../../services/map/map_camera.dart';
import '../../services/map/map_controller.dart';
import '../../services/map/map_models.dart';
import '../../services/map/map_zoom_controls.dart';
import '../../services/map/service_map_view.dart';
import '../../shared/dialogs/confirm_dialog.dart';
import '../../shared/empty_states/empty_view.dart';
import 'widgets/passenger_offer_banner.dart';
import 'widgets/passenger_offer_card.dart';
import 'widgets/pickup_navigation_panel.dart';

class DriverDashboardScreen extends ConsumerStatefulWidget {
  const DriverDashboardScreen({super.key});

  @override
  ConsumerState<DriverDashboardScreen> createState() =>
      _DriverDashboardScreenState();
}

class _DriverDashboardScreenState extends ConsumerState<DriverDashboardScreen> {
  MapController? _map;
  DriverController? _controller;

  @override
  void initState() {
    super.initState();
    _controller = ref.read(driverControllerProvider.notifier);
  }

  @override
  void dispose() {
    unawaited(_controller?.leaveScreen());
    super.dispose();
  }

  void _openPassengerSheet(PassengerRequest r, {double? distanceMeters}) {
    final service = ref.read(selectedServiceProvider);
    final driver = ref.read(driverControllerProvider).driver;
    final isMine = r.acknowledgedBy == driver?.id;
    final isAcknowledged = r.status == RequestStatus.acknowledged;
    final busy = ref.read(driverControllerProvider).busyRequestIds.contains(r.id);
    final isOfferedToMe = ref.read(driverControllerProvider).offer?.requestId == r.id;
    final offerBanner = resolvePassengerOfferBanner(
      isAcknowledged: isAcknowledged,
      isOfferedToMe: isOfferedToMe,
      hasPendingOffer: r.hasPendingOffer,
      previouslyOfferedToMe: r.previouslyOfferedToMe,
    );

    // A sheet is only ever opened from a marker tap, and a marker is only
    // ever drawn once a location has actually been disclosed to this driver
    // (see driverMarkersProvider), so this is always non-null in practice.
    if (r.hasLocation) {
      _map?.recenter(MapLatLng(r.latitude!, r.longitude!), zoom: MapCamera.localZoom);
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Center(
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
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      isAcknowledged
                          ? (isMine ? 'راكب قيد وصولك' : 'مقبول من سائق آخر')
                          : 'راكب بانتظار السيرفس',
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: AppDesignTokens.textPrimary,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppDesignTokens.space12,
                        vertical: AppDesignTokens.space4,
                      ),
                      decoration: BoxDecoration(
                        color: isAcknowledged
                            ? (isMine
                                ? AppDesignTokens.acknowledgedBg
                                : AppDesignTokens.offlineBg)
                            : AppDesignTokens.waitingBg,
                        borderRadius: AppDesignTokens.br12,
                      ),
                      child: Text(
                        isAcknowledged
                            ? (isMine ? 'تم القبول' : 'محجوز')
                            : 'بانتظار سائق',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: isAcknowledged
                              ? (isMine
                                  ? AppDesignTokens.acknowledged
                                  : AppDesignTokens.textSecondary)
                              : AppDesignTokens.waiting,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppDesignTokens.space16),
                if (distanceMeters != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppDesignTokens.space8),
                    child: Row(
                      children: [
                        const Icon(Icons.near_me_outlined,
                            size: 18, color: AppDesignTokens.textSecondary),
                        const SizedBox(width: AppDesignTokens.space8),
                        Text(
                          'المسافة التقريبية: ${GeoUtils.formatDistance(distanceMeters)}',
                          style: const TextStyle(
                            fontSize: 14,
                            color: AppDesignTokens.textSecondary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                Row(
                  children: [
                    const Icon(Icons.timer_outlined,
                        size: 18, color: AppDesignTokens.textSecondary),
                    const SizedBox(width: AppDesignTokens.space8),
                    Text(
                      'مدة الانتظار: ${GeoUtils.formatWaiting(r.createdAt)}',
                      style: const TextStyle(
                        fontSize: 14,
                        color: AppDesignTokens.textSecondary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppDesignTokens.space8),
                Row(
                  children: [
                    const Icon(Icons.navigation_outlined,
                        size: 18, color: AppDesignTokens.textSecondary),
                    const SizedBox(width: AppDesignTokens.space8),
                    Text(
                      'الوجهة: ${r.direction == Direction.aToB ? "إلى ${service?.toAreaAr ?? 'خربة الطيرة'}" : (r.direction == Direction.bToA ? "إلى ${service?.fromAreaAr ?? 'رام الله'}" : "على مسار الخط")}',
                      style: const TextStyle(
                        fontSize: 14,
                        color: AppDesignTokens.primaryTealDark,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppDesignTokens.space20),
                // Dispatch assigns each waiting passenger to one driver at a
                // time, and accepting is only possible for the passenger
                // currently offered to this driver. Which banner (if any) to
                // show is resolved once, from the server's own word on offer
                // state (`r.hasPendingOffer`), never assumed from "not offered
                // to me" alone -- see resolvePassengerOfferBanner.
                if (offerBanner == PassengerOfferBanner.offeredElsewhere)
                  Container(
                    padding: const EdgeInsets.all(AppDesignTokens.space12),
                    decoration: BoxDecoration(
                      color: AppDesignTokens.surfaceMuted,
                      borderRadius: AppDesignTokens.br12,
                    ),
                    child: const Row(
                      children: [
                        Icon(Icons.hourglass_top_rounded, size: 18, color: AppDesignTokens.textSecondary),
                        SizedBox(width: AppDesignTokens.space8),
                        Expanded(
                          child: Text(
                            'هذا الراكب معروض على سائق آخر حالياً',
                            style: TextStyle(fontSize: 14, color: AppDesignTokens.textSecondary),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (offerBanner == PassengerOfferBanner.searching)
                  Container(
                    padding: const EdgeInsets.all(AppDesignTokens.space12),
                    decoration: BoxDecoration(
                      color: AppDesignTokens.surfaceMuted,
                      borderRadius: AppDesignTokens.br12,
                    ),
                    child: const Row(
                      children: [
                        Icon(Icons.search_rounded, size: 18, color: AppDesignTokens.textSecondary),
                        SizedBox(width: AppDesignTokens.space8),
                        Expanded(
                          child: Text(
                            'جاري تحديد أقرب سائق لهذا الراكب...',
                            style: TextStyle(fontSize: 14, color: AppDesignTokens.textSecondary),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (offerBanner == PassengerOfferBanner.canManualClaim)
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppDesignTokens.space8),
                    child: Container(
                      padding: const EdgeInsets.all(AppDesignTokens.space12),
                      decoration: BoxDecoration(
                        color: AppDesignTokens.surfaceMuted,
                        borderRadius: AppDesignTokens.br12,
                      ),
                      child: const Row(
                        children: [
                          Icon(Icons.replay_circle_filled_rounded, size: 18, color: AppDesignTokens.textSecondary),
                          SizedBox(width: AppDesignTokens.space8),
                          Expanded(
                            child: Text(
                              'انتهت فرصتك السابقة، لكن يمكنك استلام هذا الراكب الآن',
                              style: TextStyle(fontSize: 14, color: AppDesignTokens.textSecondary),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (offerBanner == PassengerOfferBanner.offeredToMe ||
                    offerBanner == PassengerOfferBanner.canManualClaim)
                  SizedBox(
                    height: AppDesignTokens.primaryCtaHeight,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppDesignTokens.primaryAccent,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: AppDesignTokens.br16,
                        ),
                      ),
                      icon: const Icon(Icons.directions_bus_rounded, size: 22),
                      label: const Text(
                        'أنا جاي (قبول الطلب)',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: busy ? null : () async {
                        Navigator.of(ctx).pop();
                        try {
                          await ref
                              .read(driverControllerProvider.notifier)
                              .acknowledgePassenger(r.id);
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'تم قبول الطلب بنجاح. أنت في طريقك للراكب.',
                                ),
                              ),
                            );
                          }
                        } catch (e) {
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  e is AppException
                                      ? e.message
                                      : 'تم قبول هذا الطلب مسبقاً أو انتهت صلاحيته',
                                ),
                                backgroundColor: AppDesignTokens.error,
                              ),
                            );
                          }
                        }
                      },
                    ),
                  ),
                if (isAcknowledged && isMine)
                  SizedBox(
                    height: AppDesignTokens.primaryCtaHeight,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppDesignTokens.acknowledged,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: AppDesignTokens.br16,
                        ),
                      ),
                      icon: const Icon(Icons.check_circle_rounded, size: 22),
                      label: const Text(
                        'تم الالتقاط (ركب بالسيرفس)',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: busy ? null : () async {
                        Navigator.of(ctx).pop();
                        try {
                          await ref
                              .read(driverControllerProvider.notifier)
                              .pickupPassenger(r.id);
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'تم تأكيد ركوب الراكب بنجاح. تم تقليل مقعد.',
                                ),
                              ),
                            );
                          }
                        } catch (e) {
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  e is AppException
                                      ? e.message
                                      : 'فشل تسجيل الالتقاط',
                                ),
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
          ),
        ),
      ),
    );
  }

  void _onMarkerTap(MapMarkerData m) {
    if (m.kind == MapMarkerKind.passengerWaiting ||
        m.kind == MapMarkerKind.passengerAcknowledged) {
      final session = ref.read(driverControllerProvider);
      PassengerRequest? found;
      for (final r in [...session.waiting, ...session.acknowledged]) {
        if (r.id == m.id) {
          found = r;
          break;
        }
      }
      if (found != null && found.hasLocation) {
        final origin = _liveHere(session);
        double? distance;
        if (origin != null) {
          distance = GeoUtils.distanceMeters(
            fromLat: origin.latitude,
            fromLng: origin.longitude,
            toLat: found.latitude!,
            toLng: found.longitude!,
          );
        }
        _openPassengerSheet(found, distanceMeters: distance);
      }
    }
  }

  void _fitNavigation() {
    final nav = ref.read(pickupNavigationProvider);
    final target = nav.target;
    if (target == null || nav.following) return;
    final gps = _liveHere(ref.read(driverControllerProvider));
    final route = nav.route;
    final points = <MapLatLng>[
      if (gps != null) MapLatLng(gps.latitude, gps.longitude),
      MapLatLng(target.destination.latitude, target.destination.longitude),
      if (route != null) ...pickupRoutePoints(route),
    ];
    _map?.fitPoints(points, padding: 80);
  }

  LatLngPoint? _liveHere(DriverSession s) {
    if (s.liveGps != null) return s.liveGps;
    if (s.driver != null &&
        s.driver!.latitude != null &&
        s.driver!.longitude != null) {
      return LatLngPoint(s.driver!.latitude!, s.driver!.longitude!);
    }
    return null;
  }

  Future<void> _confirmEnd() async {
    final ok = await showConfirmDialog(
      context: context,
      title: AppStrings.endService,
      message: 'هل أنت متأكد من إنهاء العمل والتوقف عن استقبال الركاب على هذا المسار؟',
    );
    if (!ok) return;
    try {
      await ref.read(driverControllerProvider.notifier).endService();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تم إنهاء الخدمة بنجاح.')),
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
    // Only the fields shown outside the map: GPS ticks and marker changes do
    // not rebuild the header/cockpit.
    final view = ref.watch(driverControllerProvider.select((s) => (
          hasDriver: s.driver != null,
          seats: s.driver?.availableSeats ?? 0,
          tracking: s.tracking,
          loading: s.loading,
          permission: s.permission,
          direction: s.direction,
          waitingCount: s.waiting.length,
        )));
    final service = ref.watch(selectedServiceProvider);
    final waitingCount = view.waitingCount;
    final navigating = ref.watch(pickupNavigationProvider.select((n) => n.active));

    // Navigation camera: frame driver + passenger + route when navigation
    // starts / the first route arrives; follow the driver only after the
    // recenter button, and never after the user moved the map.
    ref.listen<int>(pickupNavigationProvider.select((n) => n.fitToken), (_, _) => _fitNavigation());
    ref.listen(driverControllerProvider.select((s) => s.liveGps), (_, gps) {
      if (gps != null && ref.read(pickupNavigationProvider).following) {
        _map?.follow(MapLatLng(gps.latitude, gps.longitude));
      }
    });

    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 1. Fullscreen Map (rebuilds only when markers or route change)
          Positioned.fill(
            child: Consumer(
              builder: (context, ref, _) {
                final markers = ref.watch(driverMarkersProvider);
                final routeConfig = ref.watch(routeConfigProvider).valueOrNull;
                final lines = ref.watch(driverPickupLinesProvider);
                final here = _liveHere(ref.read(driverControllerProvider));
                return ServiceMapView(
                  markers: markers,
                  routeConfig: routeConfig,
                  lines: lines,
                  userLocation: here != null
                      ? MapLatLng(here.latitude, here.longitude)
                      : null,
                  onMarkerTap: _onMarkerTap,
                  onCreated: (c) => setState(() => _map = c),
                  onUserGesture: () => ref.read(pickupNavigationProvider.notifier).stopFollowing(),
                );
              },
            ),
          ),

          // 2. Top Floating Header (Route, Direction & Online Pill)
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
                        // Status badge (Online / Offline)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppDesignTokens.space8,
                            vertical: AppDesignTokens.space4,
                          ),
                          decoration: BoxDecoration(
                            color: view.tracking
                                ? AppDesignTokens.acknowledgedBg
                                : AppDesignTokens.offlineBg,
                            borderRadius: AppDesignTokens.br12,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: view.tracking
                                      ? AppDesignTokens.acknowledged
                                      : AppDesignTokens.offline,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 6.0),
                              Text(
                                view.tracking ? 'متاح' : 'غير متصل',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: view.tracking
                                      ? AppDesignTokens.acknowledged
                                      : AppDesignTokens.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: AppDesignTokens.space12),

                        // Route & Direction
                        Expanded(
                          child: InkWell(
                            onTap: () {
                              final next = view.direction == Direction.aToB
                                  ? Direction.bToA
                                  : Direction.aToB;
                              ref
                                  .read(driverControllerProvider.notifier)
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

                        // Signout icon
                        IconButton(
                          tooltip: 'تسجيل الخروج',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.logout_rounded,
                              color: AppDesignTokens.textSecondary, size: 20),
                          onPressed: () async {
                            if (ref.read(driverControllerProvider).tracking) {
                              await ref
                                  .read(driverControllerProvider.notifier)
                                  .endService();
                            }
                            await ref.read(sessionProvider.notifier).signOut();
                            if (context.mounted) context.go(AppRoutes.login);
                          },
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
            bottom: 230,
            child: FloatingActionButton(
              heroTag: 'driver-recenter',
              mini: true,
              backgroundColor: AppDesignTokens.surface,
              foregroundColor: AppDesignTokens.primaryTealDark,
              elevation: 4,
              shape: RoundedRectangleBorder(
                borderRadius: AppDesignTokens.br16,
                side: const BorderSide(color: AppDesignTokens.border),
              ),
              onPressed: () {
                final cur = _liveHere(ref.read(driverControllerProvider));
                final routeConfig = ref.read(routeConfigProvider).valueOrNull;
                if (ref.read(pickupNavigationProvider).active) {
                  // Navigation: resume following the vehicle.
                  ref.read(pickupNavigationProvider.notifier).follow();
                  if (cur != null) {
                    _map?.recenter(MapLatLng(cur.latitude, cur.longitude), zoom: MapCamera.locationZoom);
                  }
                } else if (cur != null) {
                  _map?.recenter(
                    MapLatLng(cur.latitude, cur.longitude),
                    zoom: MapCamera.locationZoom,
                  );
                } else if (routeConfig?.bounds != null) {
                  final b = routeConfig!.bounds!;
                  _map?.fitBounds(
                    MapLatLng(b.swLat, b.swLng),
                    MapLatLng(b.neLat, b.neLng),
                    padding: routeConfig.mapPaddingPixels,
                  );
                }
              },
              child: Icon(
                navigating ? Icons.navigation_rounded : Icons.my_location_rounded,
                size: 20,
              ),
            ),
          ),
          Positioned(
            right: AppDesignTokens.space16,
            bottom: 230,
            child: MapZoomControls(controller: _map),
          ),

          // 4. Bottom Operational Floating Cockpit (Material Wrapped for guaranteed hit-testing)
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
                    padding: const EdgeInsets.all(AppDesignTokens.space16),
                    decoration: BoxDecoration(
                      color: AppDesignTokens.surface,
                      borderRadius: AppDesignTokens.br24,
                      border: Border.all(color: AppDesignTokens.border),
                    ),
                    child: !view.hasDriver
                        ? Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const EmptyView(
                                  message: ErrorMessages.vehicleRequired),
                              const SizedBox(height: AppDesignTokens.space12),
                              SizedBox(
                                width: double.infinity,
                                height: AppDesignTokens.primaryCtaHeight,
                                child: ElevatedButton(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: AppDesignTokens.primaryTealDark,
                                    foregroundColor: Colors.white,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: AppDesignTokens.br16,
                                    ),
                                  ),
                                  onPressed: () =>
                                      context.go(AppRoutes.driverSetup),
                                  child: const Text(
                                    'إكمال إعداد السيارة',
                                    style: TextStyle(fontWeight: FontWeight.bold),
                                  ),
                                ),
                              ),
                            ],
                          )
                        : Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // Operational Header: Seat stepper + Passenger queue badge
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  // Seats Stepper
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Text(
                                        'المقاعد:',
                                        style: TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.bold,
                                          color: AppDesignTokens.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      // Minus button (min 48x48 touch target)
                                      Material(
                                        color: AppDesignTokens.offlineBg,
                                        borderRadius: AppDesignTokens.br12,
                                        child: InkWell(
                                          onTap: () => ref
                                              .read(
                                                  driverControllerProvider.notifier)
                                              .changeSeats(-1),
                                          borderRadius: AppDesignTokens.br12,
                                          child: const SizedBox(
                                            width: 48,
                                            height: 48,
                                            child: Icon(
                                              Icons.remove_rounded,
                                              size: 22,
                                              color: AppDesignTokens.textPrimary,
                                            ),
                                          ),
                                        ),
                                      ),
                                      Padding(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 12),
                                        child: Text(
                                          '${view.seats}',
                                          style: const TextStyle(
                                            fontSize: 20,
                                            fontWeight: FontWeight.w900,
                                            color: AppDesignTokens.textPrimary,
                                          ),
                                        ),
                                      ),
                                      // Plus button (min 48x48 touch target)
                                      Material(
                                        color: AppDesignTokens.offlineBg,
                                        borderRadius: AppDesignTokens.br12,
                                        child: InkWell(
                                          onTap: () => ref
                                              .read(
                                                  driverControllerProvider.notifier)
                                              .changeSeats(1),
                                          borderRadius: AppDesignTokens.br12,
                                          child: const SizedBox(
                                            width: 48,
                                            height: 48,
                                            child: Icon(
                                              Icons.add_rounded,
                                              size: 22,
                                              color: AppDesignTokens.textPrimary,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),

                                  // Waiting Passengers Count Badge
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: AppDesignTokens.space12,
                                      vertical: 6.0,
                                    ),
                                    decoration: BoxDecoration(
                                      color: waitingCount > 0
                                          ? AppDesignTokens.waitingBg
                                          : AppDesignTokens.offlineBg,
                                      borderRadius: AppDesignTokens.br12,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.hail_rounded,
                                          size: 16,
                                          color: waitingCount > 0
                                              ? AppDesignTokens.waiting
                                              : AppDesignTokens.textSecondary,
                                        ),
                                        const SizedBox(width: 6),
                                        Text(
                                          waitingCount > 0
                                              ? '$waitingCount بالانتظار'
                                              : 'لا ركاب بالانتظار',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.bold,
                                            color: waitingCount > 0
                                                ? AppDesignTokens.waiting
                                                : AppDesignTokens.textSecondary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),

                              const SizedBox(height: AppDesignTokens.space16),

                              // Pickup navigation (only while driving to an acknowledged passenger)
                              const _OfferCardSlot(),
                              const PickupNavigationPanel(),

                              // Dynamic Unified CTA Button
                              _buildPrimaryActionButton(view.loading, view.permission, view.tracking),
                            ],
                          ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPrimaryActionButton(
    bool loading,
    LocationPermissionUi permission,
    bool tracking,
  ) {
    // 1. Loading state
    if (loading) {
      return SizedBox(
        width: double.infinity,
        height: AppDesignTokens.primaryCtaHeight,
        child: ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppDesignTokens.primaryAccent,
            elevation: 0,
            shape: RoundedRectangleBorder(borderRadius: AppDesignTokens.br16),
          ),
          onPressed: null,
          child: const Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(
                  color: Colors.white,
                  strokeWidth: 2.5,
                ),
              ),
              SizedBox(width: AppDesignTokens.space12),
              Text(
                'جاري تجهيز الخدمة...',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 16,
                ),
              ),
            ],
          ),
        ),
      );
    }

    // 2. Permission Missing or Disabled
    if (permission == LocationPermissionUi.serviceOff) {
      return SizedBox(
        width: double.infinity,
        height: AppDesignTokens.primaryCtaHeight,
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppDesignTokens.waiting,
            foregroundColor: Colors.white,
            elevation: 2,
            shape: RoundedRectangleBorder(borderRadius: AppDesignTokens.br16),
          ),
          icon: const Icon(Icons.location_off_rounded, size: 22),
          label: const Text(
            'فعّل خدمة الموقع (GPS) لبدء العمل',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
          ),
          onPressed: () async {
            final p = await ref
                .read(driverControllerProvider.notifier)
                .ensureLocation();
            if (p == LocationPermissionUi.granted) {
              await ref.read(driverControllerProvider.notifier).startService();
            }
          },
        ),
      );
    }

    if (permission == LocationPermissionUi.denied ||
        permission == LocationPermissionUi.deniedForever) {
      final isDeniedForever =
          permission == LocationPermissionUi.deniedForever;
      return SizedBox(
        width: double.infinity,
        height: AppDesignTokens.primaryCtaHeight,
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppDesignTokens.waiting,
            foregroundColor: Colors.white,
            elevation: 2,
            shape: RoundedRectangleBorder(borderRadius: AppDesignTokens.br16),
          ),
          icon: const Icon(Icons.security_rounded, size: 22),
          label: Text(
            isDeniedForever
                ? 'إذن الموقع محظور - اضغط للسماح'
                : 'منح إذن الموقع لبدء العمل',
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
          ),
          onPressed: () async {
            final p = await ref
                .read(driverControllerProvider.notifier)
                .ensureLocation();
            if (p == LocationPermissionUi.granted) {
              await ref.read(driverControllerProvider.notifier).startService();
            } else if (p == LocationPermissionUi.deniedForever && mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(
                    'يرجى السماح بالوصول إلى الموقع من إعدادات المتصفح أو الجهاز ثم إعادة المحاولة.',
                  ),
                  backgroundColor: AppDesignTokens.waiting,
                ),
              );
            }
          },
        ),
      );
    }

    // 3. Active / Tracking Service -> Show End Service CTA
    if (tracking) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 8),
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: AppDesignTokens.acknowledgedBg,
              borderRadius: AppDesignTokens.br12,
            ),
            child: const Center(
              child: Text(
                '● الخدمة نشطة · موقعك يظهر للركاب على الخط',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: AppDesignTokens.acknowledged,
                ),
              ),
            ),
          ),
          SizedBox(
            width: double.infinity,
            height: AppDesignTokens.secondaryButtonHeight,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppDesignTokens.error,
                side: const BorderSide(color: AppDesignTokens.error, width: 1.5),
                shape: RoundedRectangleBorder(borderRadius: AppDesignTokens.br16),
              ),
              icon: const Icon(Icons.stop_circle_outlined, size: 22),
              label: const Text(
                'إنهاء العمل على المسار',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
              ),
              onPressed: _confirmEnd,
            ),
          ),
        ],
      );
    }

    // 4. Inactive -> Primary Start Service CTA (Emerald)
    return SizedBox(
      width: double.infinity,
      height: AppDesignTokens.primaryCtaHeight,
      child: ElevatedButton.icon(
        style: ElevatedButton.styleFrom(
          backgroundColor: AppDesignTokens.primaryAccent,
          foregroundColor: Colors.white,
          elevation: 2,
          shape: RoundedRectangleBorder(borderRadius: AppDesignTokens.br16),
        ),
        icon: const Icon(Icons.navigation_rounded, size: 24),
        label: const Text(
          'بدء العمل على المسار',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        onPressed: () async {
          try {
            await ref.read(driverControllerProvider.notifier).startService();
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text(AppStrings.serviceStarted)),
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
        },
      ),
    );
  }
}

/// Shows the dispatch offer card whenever this driver is holding one.
///
/// Watches only the offer slice of the session, so the rest of the dashboard
/// (map, markers, GPS) does not rebuild when an offer arrives or lapses.
class _OfferCardSlot extends ConsumerWidget {
  const _OfferCardSlot();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final offer = ref.watch(driverControllerProvider.select((s) => s.hasLiveOffer ? s.offer : null));
    if (offer == null) return const SizedBox.shrink();
    final busy = ref.watch(
      driverControllerProvider.select((s) => s.busyRequestIds.contains(offer.requestId)),
    );
    final controller = ref.read(driverControllerProvider.notifier);
    return Padding(
      padding: const EdgeInsets.only(bottom: AppDesignTokens.space12),
      child: PassengerOfferCard(
        offer: offer,
        busy: busy,
        onAccept: () => controller.acknowledgePassenger(offer.requestId),
        onDecline: controller.declineOffer,
      ),
    );
  }
}
