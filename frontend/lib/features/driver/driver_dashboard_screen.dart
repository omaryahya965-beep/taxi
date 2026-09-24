import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants/app_strings.dart';
import '../../core/errors/app_exception.dart';
import '../../core/routing/app_router.dart';
import '../../core/theme/design_tokens.dart';
import '../../core/utils/geo_utils.dart';
import '../../models/enums.dart';
import '../../models/profile.dart';
import '../../providers/auth_provider.dart';
import '../../providers/driver_provider.dart';
import '../../providers/map_provider.dart';
import '../../providers/service_provider.dart';
import '../../services/location_service.dart';
import '../../services/map/map_camera.dart';
import '../../services/map/map_controller.dart';
import '../../services/map/map_models.dart';
import '../../services/map/map_zoom_controls.dart';
import '../../services/map/service_map_view.dart';
import '../../shared/dialogs/confirm_dialog.dart';
import '../../shared/empty_states/empty_view.dart';
import 'widgets/approach_actions.dart';

/// A presence-only live map: this driver sees every active passenger in
/// their own partition. There is no assignment, offer, or pickup concept --
/// that was an earlier dispatch subsystem, since removed entirely.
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

  /// Switch to another line. A driver may only work one line at a time, so an
  /// active shift has to be ended first -- the server refuses a shift on a
  /// second service anyway (see backend/drivers/shift.py), this just says so
  /// before the round-trip.
  void _changeLine() {
    if (ref.read(driverControllerProvider).tracking) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('أنهِ السيرفس أولاً قبل تغيير خط العمل.')),
      );
      return;
    }
    ref.read(selectedServiceProvider.notifier).clear();
    context.go(AppRoutes.service);
  }

  void _openPassengerSheet(PassengerRequest r, {double? distanceMeters}) {
    final service = ref.read(selectedServiceProvider);

    // A sheet is only ever opened from a marker tap, and a marker is only
    // ever drawn once a location has actually been disclosed to this driver
    // (see driverMarkersProvider), so this is always non-null in practice.
    if (r.hasLocation) {
      _map?.recenter(
        MapLatLng(r.latitude!, r.longitude!),
        zoom: MapCamera.localZoom,
      );
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      // Tapping anywhere on the sheet (not just dragging it down) closes it:
      // Center() otherwise fills the whole route, so only its actual card
      // (not the transparent area around it) would ever receive a tap, and
      // the dismiss barrier underneath never gets one at all.
      builder: (ctx) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => Navigator.of(ctx).pop(),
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
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'راكب بانتظار السيرفس',
                        style: TextStyle(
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
                          color: AppDesignTokens.waitingBg,
                          borderRadius: AppDesignTokens.br12,
                        ),
                        child: const Text(
                          'بانتظار سيرفس',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: AppDesignTokens.waiting,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppDesignTokens.space16),
                  if (distanceMeters != null)
                    Padding(
                      padding: const EdgeInsets.only(
                        bottom: AppDesignTokens.space8,
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.near_me_outlined,
                            size: 18,
                            color: AppDesignTokens.textSecondary,
                          ),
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
                      const Icon(
                        Icons.timer_outlined,
                        size: 18,
                        color: AppDesignTokens.textSecondary,
                      ),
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
                      const Icon(
                        Icons.navigation_outlined,
                        size: 18,
                        color: AppDesignTokens.textSecondary,
                      ),
                      const SizedBox(width: AppDesignTokens.space8),
                      Text(
                        'الوجهة: ${r.direction == Direction.aToB ? "إلى ${service?.displayToAreaAr ?? ''}" : (r.direction == Direction.bToA ? "إلى ${service?.fromAreaAr ?? ''}" : "على مسار الخط")}',
                        style: const TextStyle(
                          fontSize: 14,
                          color: AppDesignTokens.primaryTealDark,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppDesignTokens.space16),
                  ApproachActions(requestId: r.id),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _onMarkerTap(MapMarkerData m) {
    if (m.kind == MapMarkerKind.passengerWaiting) {
      final session = ref.read(driverControllerProvider);
      PassengerRequest? found;
      for (final r in session.waiting) {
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

  LatLngPoint? _liveHere(DriverSession s) {
    if (s.liveGps != null) return s.liveGps;
    if (s.driver != null &&
        s.driver!.latitude != null &&
        s.driver!.longitude != null) {
      return LatLngPoint(s.driver!.latitude!, s.driver!.longitude!);
    }
    return null;
  }

  /// Shared by every "بدء العمل" entry point (including the ones reached via
  /// a permission prompt) so a rejection -- e.g. `outside_service_area` when
  /// starting outside the selected line's confirmed area -- always surfaces
  /// the server's Arabic message instead of being silently dropped.
  Future<void> _startService() async {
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
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('تم إنهاء الخدمة بنجاح.')));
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

  void _onMapCreated(MapController c) => setState(() => _map = c);

  /// The map subtree, built once per screen and reused on every rebuild of
  /// this dashboard, so cockpit/header state (loading, seat count, status
  /// text) never reaches the map; only the providers it watches itself
  /// (markers, route) rebuild it. On Flutter Web any rebuild that reaches the
  /// map repaints the whole scene. See docs/MAPS_AND_GEO.md "Web rendering".
  late final Widget _mapLayer = Consumer(
    builder: (context, ref, _) {
      final markers = ref.watch(driverMarkersProvider);
      final routeConfig = ref.watch(routeConfigProvider).valueOrNull;
      final here = _liveHere(ref.read(driverControllerProvider));
      return ServiceMapView(
        markers: markers,
        routeConfig: routeConfig,
        userLocation: here != null
            ? MapLatLng(here.latitude, here.longitude)
            : null,
        onMarkerTap: _onMarkerTap,
        onCreated: _onMapCreated,
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    // Only the fields shown outside the map: GPS ticks and marker changes do
    // not rebuild the header/cockpit.
    final view = ref.watch(
      driverControllerProvider.select(
        (s) => (
          hasDriver: s.driver != null,
          seats: s.driver?.availableSeats ?? 0,
          tracking: s.tracking,
          loading: s.loading,
          permission: s.permission,
          locating: !s.gpsReady && !s.gpsFailed,
          direction: s.direction,
          waitingCount: s.waiting.length,
        ),
      ),
    );
    final service = ref.watch(selectedServiceProvider);
    final waitingCount = view.waitingCount;

    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 1. Fullscreen Map (rebuilds only when markers or route change)
          Positioned.fill(child: _mapLayer),

          // 2. Top Floating Header (Route, Direction & Online Pill)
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
                          tooltip: 'تغيير خط العمل',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.alt_route_rounded,
                            color: AppDesignTokens.textSecondary,
                            size: 20,
                          ),
                          onPressed: _changeLine,
                        ),

                        // Signout icon
                        IconButton(
                          tooltip: 'تسجيل الخروج',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.logout_rounded,
                            color: AppDesignTokens.textSecondary,
                            size: 20,
                          ),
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
                if (cur != null) {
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
              child: const Icon(Icons.my_location_rounded, size: 20),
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
                                message: ErrorMessages.vehicleRequired,
                              ),
                              const SizedBox(height: AppDesignTokens.space12),
                              SizedBox(
                                width: double.infinity,
                                height: AppDesignTokens.primaryCtaHeight,
                                child: ElevatedButton(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor:
                                        AppDesignTokens.primaryTealDark,
                                    foregroundColor: Colors.white,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: AppDesignTokens.br16,
                                    ),
                                  ),
                                  onPressed: () =>
                                      context.go(AppRoutes.driverSetup),
                                  child: const Text(
                                    'إكمال إعداد السيارة',
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                    ),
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
                                                driverControllerProvider
                                                    .notifier,
                                              )
                                              .changeSeats(-1),
                                          borderRadius: AppDesignTokens.br12,
                                          child: const SizedBox(
                                            width: 48,
                                            height: 48,
                                            child: Icon(
                                              Icons.remove_rounded,
                                              size: 22,
                                              color:
                                                  AppDesignTokens.textPrimary,
                                            ),
                                          ),
                                        ),
                                      ),
                                      Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                        ),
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
                                                driverControllerProvider
                                                    .notifier,
                                              )
                                              .changeSeats(1),
                                          borderRadius: AppDesignTokens.br12,
                                          child: const SizedBox(
                                            width: 48,
                                            height: 48,
                                            child: Icon(
                                              Icons.add_rounded,
                                              size: 22,
                                              color:
                                                  AppDesignTokens.textPrimary,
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
                                              ? '$waitingCount بانتظار السيرفس'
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

                              // Dynamic Unified CTA Button
                              _buildPrimaryActionButton(
                                view.loading,
                                view.permission,
                                view.tracking,
                                view.locating,
                              ),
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
    bool locating,
  ) {
    // 1. Loading state, or GPS still being prepared (Start would otherwise
    // block for seconds after the tap): a lightweight disabled state instead.
    final preparingGps =
        !loading &&
        !tracking &&
        locating &&
        (permission == LocationPermissionUi.granted ||
            permission == LocationPermissionUi.unknown);
    if (loading || preparingGps) {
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
          child: Row(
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
                locating ? 'جاري تحديد موقعك...' : 'جاري تجهيز الخدمة...',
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
              await _startService();
            }
          },
        ),
      );
    }

    if (permission == LocationPermissionUi.denied ||
        permission == LocationPermissionUi.deniedForever) {
      final isDeniedForever = permission == LocationPermissionUi.deniedForever;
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
              await _startService();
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
                side: const BorderSide(
                  color: AppDesignTokens.error,
                  width: 1.5,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: AppDesignTokens.br16,
                ),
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
        onPressed: _startService,
      ),
    );
  }
}
