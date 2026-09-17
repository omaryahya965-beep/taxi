import '../models/profile.dart';

abstract class ServiceRepository {
  Future<List<ServiceRoute>> listActive();
  Future<ServiceRoute?> getById(String id);

  /// Route geometry + map configuration; null when unavailable.
  Future<RouteConfig?> getRouteConfig(String id);
}
