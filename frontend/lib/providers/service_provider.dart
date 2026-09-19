import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/cache/route_cache.dart';
import '../core/constants/app_strings.dart';
import '../models/enums.dart';
import '../models/profile.dart';
import 'auth_provider.dart';
import '../core/utils/dev_log.dart';

final servicesListProvider = FutureProvider<List<ServiceRoute>>((ref) async {
  ref.keepAlive();
  return ref.watch(serviceRepositoryProvider).listActive();
});

/// The one line (Service) the whole app is currently operating on.
///
/// Everything service-scoped derives from this: RouteConfig and therefore the
/// service-area bubble, outside-area mask, route line, office marker and map
/// bounds, plus the passenger/driver snapshots, the realtime partition, and
/// which service "أنا هون" / "ابدأ السيرفس" act on. There is deliberately no
/// second source of truth for "which service" anywhere in the app.
class SelectedServiceNotifier extends Notifier<ServiceRoute?> {
  Direction _direction = Direction.aToB;

  @override
  ServiceRoute? build() => null;

  /// The direction chosen together with the line on the selection screen.
  /// Set before [state] changes so the controllers, which rebuild themselves
  /// synchronously when the line changes, start on the right partition
  /// instead of on the default one.
  Direction get chosenDirection => _direction;

  /// Pre-select a line only when there is genuinely nothing to choose.
  ///
  /// With several active lines the passenger/driver must pick one explicitly
  /// (the selection screen is also where the direction is chosen), so this
  /// never silently restores or guesses a line -- callers route to
  /// [AppRoutes.service] while the selection is still null.
  Future<void> loadSaved(List<ServiceRoute> routes) async {
    if (routes.length != 1) return;
    await select(routes.first);
  }

  Future<void> select(ServiceRoute route, {Direction? direction}) async {
    if (direction != null) _direction = direction;
    state = route;
    await ref
        .read(sharedPreferencesProvider)
        .setString(StorageKeys.selectedServiceId, route.id);
  }

  /// Drop the current line, sending the app back to the selection screen.
  /// Service-scoped state (markers, snapshots, realtime) tears itself down in
  /// response -- see PassengerController/DriverController.
  void clear() => state = null;

  /// The line chosen last time, used only to highlight it in the selection
  /// screen -- never to enter the map without an explicit choice.
  String? get lastSelectedId =>
      ref.read(sharedPreferencesProvider).getString(StorageKeys.selectedServiceId);
}

final selectedServiceProvider =
    NotifierProvider<SelectedServiceNotifier, ServiceRoute?>(
  SelectedServiceNotifier.new,
);

final routeConfigProvider = FutureProvider<RouteConfig?>((ref) async {
  final service = ref.watch(selectedServiceProvider);
  if (service == null) return null;

  // 1. Try instant cache lookup
  final cached = await RouteCache.get(service.id);
  if (cached != null && cached.version >= service.version) {
    return cached;
  }

  // 2. Fetch authoritative geometry/config from the backend.
  try {
    final config =
        await ref.read(serviceRepositoryProvider).getRouteConfig(service.id);
    if (config != null) {
      await RouteCache.save(config);
      return config;
    }
  } catch (e) {
    devLog('route config fetch failed, using cache: $e');
  }

  return cached;
});
