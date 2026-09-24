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
import '../../providers/map_provider.dart';
import '../../providers/passenger_provider.dart';
import '../../providers/service_provider.dart';
import '../../services/location_service.dart';
import '../../services/map/map_camera.dart';
import '../../services/map/map_controller.dart';
import '../../services/map/map_models.dart';
import '../../services/map/map_zoom_controls.dart';
import '../../services/map/service_map_view.dart';
import 'widgets/pickup_selection_panel.dart';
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

  /// Switch to another line. An active "أنا هون" is tied to this line's
  /// partition, so it must be cancelled first rather than silently moved or
  /// left stranded where its drivers can no longer be seen.
  /// Switching lines: an active "أنا هون" (or an unconfirmed pickup
  /// selection) on the line being left is cancelled immediately and
  /// automatically -- see PassengerController._switchService, triggered by
  /// clearing the selected service below -- rather than asking the passenger
  /// to cancel first. A waiting passenger must never accidentally remain
  /// visible on a line they just left.
  void _changeLine() {
    final wasWaiting = ref.read(passengerControllerProvider).isWaiting;
    ref.read(selectedServiceProvider.notifier).clear();
    context.go(AppRoutes.service);
    if (wasWaiting && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم إلغاء طلب الانتظار على الخط السابق.')),
      );
    }
  }

  /// A single session must never appear as an active passenger while also
  /// operating as a driver: cancel any waiting request and release every
  /// passenger-side resource (GPS, heartbeat, realtime) immediately, with no
  /// grace period, before ever navigating to the role screen.
  Future<void> _switchToDriverRole() async {
    await ref.read(passengerControllerProvider.notifier).leaveForOtherRole();
    if (mounted) context.go(AppRoutes.role);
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
    final distance =
        found.latitude == null || found.longitude == null || origin == null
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
        // Tapping anywhere on the sheet (not just dragging it down) closes
        // it: Center() otherwise fills the whole route, so only its actual
        // card would ever receive a tap, and the dismiss barrier underneath
        // never gets one at all.
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => Navigator.of(context).pop(),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: AppDesignTokens.maxCardWidth,
              ),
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
                        const Icon(
                          Icons.airline_seat_recline_normal_rounded,
                          size: 18,
                          color: AppDesignTokens.textSecondary,
                        ),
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
                          const Icon(
                            Icons.near_me_outlined,
                            size: 18,
                            color: AppDesignTokens.textSecondary,
                          ),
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
                        const Icon(
                          Icons.access_time_rounded,
                          size: 18,
                          color: AppDesignTokens.textSecondary,
                        ),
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
    if (passenger.isWaiting) {
      try {
        await ref.read(passengerControllerProvider.notifier).cancelWaiting();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('تم إلغاء طلب الانتظار.')),
          );
        }
      } catch (e) {
        if (mounted) _showError(e);
      }
      return;
    }
    // Step 1 of "أنا هون": open pickup selection on the map instead of
    // registering immediately -- see _onConfirmPickup for step 2.
    try {
      await ref
          .read(passengerControllerProvider.notifier)
          .beginPickupSelection();
      if (!mounted) return;
      final sel = ref.read(passengerControllerProvider).pickupSelection;
      if (sel != null) {
        await _map?.recenter(
          MapLatLng(sel.selected.latitude, sel.selected.longitude),
          zoom: MapCamera.locationZoom,
        );
      }
    } catch (e) {
      if (mounted) _showError(e);
    }
  }

  Future<void> _onConfirmPickup() async {
    try {
      await ref.read(passengerControllerProvider.notifier).confirmPickup();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('أنت ظاهر للسائقين الآن.'),
            backgroundColor: AppDesignTokens.acknowledged,
          ),
        );
      }
    } catch (e) {
      if (mounted) _showError(e);
    }
  }

  Future<void> _onUseCurrentLocationForPickup() async {
    try {
      await ref.read(passengerControllerProvider.notifier).resetPickupToGps();
    } catch (e) {
      if (mounted) _showError(e);
    }
  }

  void _showError(Object e) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(e is AppException ? e.message : ErrorMessages.generic),
        backgroundColor: AppDesignTokens.error,
      ),
    );
  }

  void _onMapCreated(MapController c) => setState(() => _map = c);

  /// The map subtree, built once per screen and reused on every rebuild of
  /// this dashboard, so header/bottom-card state ("أنت ظاهر للسائقين", busy,
  /// timers...) never reaches the map; only the providers it watches itself
  /// (markers, route, pickup mode) rebuild it. On Flutter Web any rebuild
  /// that reaches the map repaints the whole scene. See docs/MAPS_AND_GEO.md
  /// "Web rendering".
  late final Widget _mapLayer = Consumer(
    builder: (context, ref, _) {
      final markers = ref.watch(passengerMarkersProvider);
      final routeConfig = ref.watch(routeConfigProvider).valueOrNull;
      final origin = ref.read(passengerControllerProvider).mapOrigin;
      final pickingUp = ref.watch(
        passengerControllerProvider.select((s) => s.pickupSelection != null),
      );
      return ServiceMapView(
        markers: markers,
        routeConfig: routeConfig,
        userLocation: origin == null
            ? null
            : MapLatLng(origin.latitude, origin.longitude),
        onMarkerTap: _openDriver,
        onCreated: _onMapCreated,
        // Pickup selection only: tap-to-place and drag-to-adjust the
        // one movable marker. Both routes update through the same
        // validated setter, never a raw write to the request.
        onMapTap: pickingUp
            ? (point) => ref
                  .read(passengerControllerProvider.notifier)
                  .updatePickupSelection(
                    LatLngPoint(point.latitude, point.longitude),
                  )
            : null,
        draggableMarkerId: pickingUp
            ? kPickupSelectionMarkerId
            : null,
        onMarkerDrag: pickingUp
            ? (point) => ref
                  .read(passengerControllerProvider.notifier)
                  .updatePickupSelection(
                    LatLngPoint(point.latitude, point.longitude),
                  )
            : null,
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    // Only what the header and bottom card show: GPS ticks and driver movement
    // do not rebuild them unless a visible value changes.
    final view = ref.watch(
      passengerControllerProvider.select((s) {
        final nearby = s.nearbyDrivers;
        return (
          direction: s.direction,
          isWaiting: s.isWaiting,
          loading: s.loading,
          busy: s.busy,
          waitingSince: s.myRequest?.createdAt,
          driverComing: s.isWaiting && s.myRequest?.approachingDriverId != null,
          nearbyCount: nearby.length,
          totalSeats: nearby.fold<int>(0, (p, d) => p + d.availableSeats),
          locating:
              !s.isWaiting &&
              s.userLocation == null &&
              s.permission == LocationPermissionUi.granted,
          pickupActive: s.pickupSelection != null,
          pickupGpsAvailable: s.pickupSelection?.gpsAvailable ?? true,
          pickupOutOfRange: s.pickupSelection?.outOfRange ?? false,
          pickupBusy: s.pickupSelection?.busy ?? false,
        );
      }),
    );
    final service = ref.watch(selectedServiceProvider);
    final hasNearby = view.nearbyCount > 0;

    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 1. Fullscreen Geographic Base Map (rebuilds only on marker/route changes)
          Positioned.fill(child: _mapLayer),

          // 2. Top Floating Header (Route, Direction Switcher & Availability)
          Positioned(
            top: MediaQuery.of(context).padding.top + AppDesignTokens.space12,
            left: AppDesignTokens.space16,
            right: AppDesignTokens.space16,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: AppDesignTokens.maxCardWidth,
                ),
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
                            // Switching direction mid pickup-selection would
                            // change which drivers/partition the confirmed
                            // point applies to; keep it stable until the
                            // selection is confirmed or cancelled.
                            onTap: view.pickupActive
                                ? null
                                : () {
                                    final next =
                                        view.direction == Direction.aToB
                                        ? Direction.bToA
                                        : Direction.aToB;
                                    ref
                                        .read(
                                          passengerControllerProvider.notifier,
                                        )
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
                                            ? '${service?.fromAreaAr ?? ""} ← ${service?.displayToAreaAr ?? ""}'
                                            : '${service?.displayToAreaAr ?? ""} ← ${service?.fromAreaAr ?? ""}',
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.bold,
                                          color: AppDesignTokens.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      const Icon(
                                        Icons.swap_horiz_rounded,
                                        size: 16,
                                        color: AppDesignTokens.primaryTealDark,
                                      ),
                                    ],
                                  ),
                                  Text(
                                    service?.displayNameAr ?? '',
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

                        // Change line
                        IconButton(
                          tooltip: 'تغيير خط السيرفس',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.alt_route_rounded,
                            color: AppDesignTokens.textSecondary,
                            size: 20,
                          ),
                          onPressed: _changeLine,
                        ),

                        // Role switch
                        IconButton(
                          tooltip: 'التبديل إلى سائق',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.person_outline_rounded,
                            color: AppDesignTokens.textSecondary,
                            size: 20,
                          ),
                          onPressed: _switchToDriverRole,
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
            bottom:
                MediaQuery.of(context).padding.bottom + AppDesignTokens.space16,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: AppDesignTokens.maxCardWidth,
                ),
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
                    child: view.pickupActive
                        ? PickupSelectionPanel(
                            gpsAvailable: view.pickupGpsAvailable,
                            outOfRange: view.pickupOutOfRange,
                            busy: view.pickupBusy || view.busy,
                            onUseCurrentLocation:
                                _onUseCurrentLocationForPickup,
                            onConfirm: _onConfirmPickup,
                            onCancel: () => ref
                                .read(passengerControllerProvider.notifier)
                                .cancelPickupSelection(),
                          )
                        : _buildBottomCardContent(
                            view.isWaiting,
                            view.driverComing,
                            view.loading || view.busy,
                            view.waitingSince,
                            view.locating,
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

  Widget _buildBottomCardContent(
    bool isWaiting,
    bool driverComing,
    bool busy,
    DateTime? waitingSince,
    bool locating,
  ) {
    // Active presence: visible to drivers.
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
                    decoration: BoxDecoration(
                      color: driverComing
                          ? AppDesignTokens.acknowledged
                          : AppDesignTokens.waiting,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  // "أنا جاي": server-confirmed via the realtime update of this
                  // very request; falls back to the waiting text on release.
                  driverComing
                      ? const Text(
                          'سائق جايك',
                          key: ValueKey('passenger-driver-coming'),
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: AppDesignTokens.acknowledged,
                          ),
                        )
                      : const Text(
                          'أنت ظاهر للسائقين الآن — بانتظار سائق',
                          key: ValueKey('passenger-visible'),
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: AppDesignTokens.textPrimary,
                          ),
                        ),
                ],
              ),
              WaitingTimerText(since: waitingSince ?? DateTime.now()),
            ],
          ),
          const SizedBox(height: AppDesignTokens.space16),
          SizedBox(
            width: double.infinity,
            height: AppDesignTokens.secondaryButtonHeight,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppDesignTokens.error,
                side: const BorderSide(
                  color: AppDesignTokens.error,
                  width: 1.5,
                ),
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
                'إلغاء',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
              ),
              onPressed: busy ? null : _onWaitPressed,
            ),
          ),
        ],
      );
    }

    // Idle: ready to become visible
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
                children: [
                  const Text(
                    'جاهز للسيرفس؟',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: AppDesignTokens.textPrimary,
                    ),
                  ),
                  Text(
                    // Never claims a location before a real GPS fix exists --
                    // see passengerMarkersProvider and docs/MAPS_AND_GEO.md
                    // "Mobile startup".
                    locating
                        ? 'جاري تحديد موقعك...'
                        : 'اضغط أدناه لمشاركة موقعك مع السائقين',
                    key: locating ? const ValueKey('locating-indicator') : null,
                    style: const TextStyle(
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
              shape: RoundedRectangleBorder(borderRadius: AppDesignTokens.br16),
            ),
            icon: busy
                ? const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.hail_rounded, size: 24),
            label: const Text(
              'أنا هون (بستنى سيرفس)',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
            ),
            onPressed: busy ? null : _onWaitPressed,
          ),
        ),
      ],
    );
  }
}
