import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/cache/route_cache.dart';
import '../core/constants/app_strings.dart';
import '../models/profile.dart';
import 'auth_provider.dart';
import '../core/utils/dev_log.dart';

final servicesListProvider = FutureProvider<List<ServiceRoute>>((ref) async {
  ref.keepAlive();
  return ref.watch(serviceRepositoryProvider).listActive();
});

class SelectedServiceNotifier extends Notifier<ServiceRoute?> {
  @override
  ServiceRoute? build() => null;

  Future<void> loadSaved(List<ServiceRoute> routes) async {
    if (routes.isEmpty) return;
    final prefs = ref.read(sharedPreferencesProvider);
    final saved = prefs.getString(StorageKeys.selectedServiceId);
    ServiceRoute chosen = routes.first;
    for (final r in routes) {
      if (r.id == saved) chosen = r;
    }
    state = chosen;
  }

  Future<void> select(ServiceRoute route) async {
    state = route;
    await ref
        .read(sharedPreferencesProvider)
        .setString(StorageKeys.selectedServiceId, route.id);
  }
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
