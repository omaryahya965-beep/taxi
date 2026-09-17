import 'dart:async';

import '../../core/constants/app_strings.dart';
import '../../core/errors/app_exception.dart';
import '../../core/network/api_exception.dart';
import '../../core/network/auth_session_manager.dart';
import '../../models/enums.dart';
import '../../models/profile.dart';
import '../auth_repository.dart';
import '../profile_repository.dart';
import '../service_repository.dart';
import 'django_backend.dart';
import 'django_mappers.dart';

/// Drivers: email + password → JWT. Passengers: invisible guest session.
class DjangoAuthRepository implements AuthRepository {
  DjangoAuthRepository(this.backend) {
    _roleSub = backend.session.roleChanges.listen((_) => _emit());
  }

  final DjangoBackend backend;
  final _users = StreamController<AppUser?>.broadcast();
  // ignore: unused_field
  late final StreamSubscription<SessionRole> _roleSub;

  AuthSessionManager get _session => backend.session;

  void _emit() {
    if (!_users.isClosed) _users.add(currentUser);
  }

  @override
  Stream<AppUser?> authStateChanges() => _users.stream;

  @override
  AppUser? get currentUser {
    switch (_session.role) {
      case SessionRole.driver:
        final account = _session.driverAccount;
        if (account == null) return null;
        return AppUser(id: account.id, email: account.email);
      case SessionRole.guest:
        final id = _session.guestId;
        if (id == null) return null;
        return AppUser(id: id, isAnonymous: true);
      case SessionRole.none:
        return null;
    }
  }

  @override
  bool get isAnonymousSession => _session.role == SessionRole.guest;

  @override
  Future<void> signIn({required String email, required String password}) async {
    await backend.closeRealtime();
    try {
      await backend.auth.login(email, password);
    } on ApiException catch (e) {
      if (e.code == 'network_error' || e.code == 'rate_limited' || e.code == 'not_a_driver') {
        rethrow;
      }
      throw const AppException(ErrorMessages.loginFailed, code: 'invalid_credentials');
    }
  }

  @override
  Future<void> signUp({
    required String email,
    required String password,
    required String fullName,
    required AppRole role,
    String? phone,
  }) async {
    if (role != AppRole.driver) {
      throw const AppException(ErrorMessages.unauthorized);
    }
    await backend.closeRealtime();
    await backend.auth.register(
      email: email,
      password: password,
      fullName: fullName,
      phone: phone,
    );
  }

  @override
  Future<void> resetPassword(String email) async {
    throw const AppException(
      'إعادة تعيين كلمة المرور تتم عن طريق إدارة السيرفس. تواصل مع الإدارة.',
      code: 'reset_via_admin',
    );
  }

  @override
  Future<void> signInAnonymously() async {
    if (_session.role == SessionRole.driver) {
      await signOut();
    }
    try {
      await _session.ensureGuestSession();
    } on AppException {
      rethrow;
    } catch (_) {
      throw const AppException(ErrorMessages.guestSessionFailed);
    }
  }

  @override
  Future<void> signOut() async {
    await backend.closeRealtime();
    if (_session.role == SessionRole.driver) {
      try {
        await backend.auth.logout();
      } catch (_) {
        // Best effort: the local session is cleared regardless.
      }
    }
    await _session.deactivate();
  }
}

/// Profiles are derived from the authenticated principal, not stored client-side.
class DjangoProfileRepository implements ProfileRepository {
  DjangoProfileRepository(this.backend);

  final DjangoBackend backend;

  @override
  Future<Profile?> getById(String id) async {
    final session = backend.session;
    final now = DateTime.now().toUtc();
    if (session.role == SessionRole.driver && session.driverAccount?.id == id) {
      final account = session.driverAccount!;
      return Profile(
        id: id,
        fullName: account.fullName.isEmpty ? 'سائق' : account.fullName,
        role: AppRole.driver,
        createdAt: now,
        updatedAt: now,
      );
    }
    if (session.role == SessionRole.guest && session.guestId == id) {
      return Profile(
        id: id,
        role: AppRole.passenger,
        isGuest: true,
        createdAt: now,
        updatedAt: now,
      );
    }
    return null;
  }

  @override
  Future<Profile> setRole({required String id, required AppRole role}) async {
    final profile = await getById(id);
    // Roles are fixed server-side: a guest is a passenger, a driver account is a driver.
    if (profile == null || profile.role != role) {
      throw const AppException(ErrorMessages.unauthorized);
    }
    return profile;
  }
}

class DjangoServiceRepository implements ServiceRepository {
  DjangoServiceRepository(this.backend);

  final DjangoBackend backend;

  @override
  Future<List<ServiceRoute>> listActive() async {
    final rows = await backend.services.list();
    return rows.map(DjangoMappers.serviceRoute).toList();
  }

  @override
  Future<ServiceRoute?> getById(String id) async {
    try {
      return DjangoMappers.serviceRoute(await backend.services.detail(id));
    } on ApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  @override
  Future<RouteConfig?> getRouteConfig(String id) async {
    try {
      return DjangoMappers.routeConfig(await backend.services.detail(id));
    } on ApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }
}
