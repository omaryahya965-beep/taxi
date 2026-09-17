import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../models/route_config.dart';

class RouteCache {
  RouteCache._();

  static const String _prefix = 'route_config_';

  static String _key(String serviceId) => '$_prefix$serviceId';

  static Future<void> save(RouteConfig config) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = jsonEncode(config.toJson());
      await prefs.setString(_key(config.id), raw);
    } catch (_) {
      // Best-effort caching
    }
  }

  static Future<RouteConfig?> get(String serviceId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key(serviceId));
      if (raw == null) return null;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return RouteConfig.fromJson(map);
    } catch (_) {
      return null;
    }
  }

  static Future<bool> shouldRefresh(String serviceId, int latestVersion) async {
    final cached = await get(serviceId);
    if (cached == null) return true;
    return latestVersion > cached.version;
  }

  static Future<void> clear(String serviceId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key(serviceId));
    } catch (_) {}
  }
}
