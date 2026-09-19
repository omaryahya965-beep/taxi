import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/config/env.dart';
import '../core/constants/app_strings.dart';
import '../core/errors/app_exception.dart';
import '../models/enums.dart';
import '../models/profile.dart';
import '../repositories/auth_repository.dart';
import '../repositories/django/django_auth_repository.dart';
import '../repositories/django/django_backend.dart';
import '../repositories/django/django_driver_repository.dart';
import '../repositories/django/django_passenger_repository.dart';
import '../repositories/driver_report_repository.dart';
import '../repositories/driver_repository.dart';
import '../repositories/passenger_repository.dart';
import '../repositories/profile_repository.dart';
import '../repositories/service_repository.dart';
import '../services/dev/dev_location_override.dart';
import '../services/location_service.dart';

final appConfigProvider = Provider<AppConfig>((ref) => AppConfig.fromEnv());

/// Backend wiring, created in `main()` before the first frame (restores tokens).
final djangoBackendProvider = Provider<DjangoBackend>((ref) {
  throw StateError('djangoBackendProvider must be overridden in main()');
});

final authRepositoryProvider = Provider<AuthRepository>(
  (ref) => DjangoAuthRepository(ref.watch(djangoBackendProvider)),
);

final profileRepositoryProvider = Provider<ProfileRepository>(
  (ref) => DjangoProfileRepository(ref.watch(djangoBackendProvider)),
);

final serviceRepositoryProvider = Provider<ServiceRepository>(
  (ref) => DjangoServiceRepository(ref.watch(djangoBackendProvider)),
);

final driverRepositoryProvider = Provider<DriverRepository>(
  (ref) => DjangoDriverRepository(ref.watch(djangoBackendProvider)),
);

final passengerRepositoryProvider = Provider<PassengerRepository>(
  (ref) => DjangoPassengerRepository(ref.watch(djangoBackendProvider)),
);

final reportRepositoryProvider = Provider<DriverReportRepository>(
  (ref) => DjangoDriverReportRepository(ref.watch(djangoBackendProvider)),
);

final locationServiceProvider = Provider<LocationService>((ref) {
  // DEV/TEST ONLY, see dev_location_override.dart. Decided by a compile-time
  // dart-define, so it is settled before the first frame -- it cannot depend
  // on whether auth has loaded yet, and needs no provider rebuild to take
  // effect. kDebugMode makes it inert in any release build.
  final devPoint = devFixedDriverLocation;
  if (devPoint != null) {
    logDevLocationOverrideStatus();
    return DevOverrideLocationService(devPoint);
  }
  return LocationService();
});

final sharedPreferencesProvider = Provider<SharedPreferences>((ref) {
  throw UnimplementedError('prefs override required');
});

class SessionState {
  const SessionState({
    this.user,
    this.profile,
    this.loading = true,
    this.error,
  });

  final AppUser? user;
  final Profile? profile;
  final bool loading;
  final String? error;

  bool get isAuthenticated => user != null;
  bool get isGuestPassenger =>
      user != null && (user!.isAnonymous || (profile?.isGuest ?? false));
  bool get isDriver => profile?.role == AppRole.driver;
}

class SessionNotifier extends Notifier<SessionState> {
  @override
  SessionState build() {
    final repo = ref.watch(authRepositoryProvider);
    final sub = repo.authStateChanges().listen((user) async {
      if (user == null) {
        state = const SessionState(loading: false);
        return;
      }
      await _loadProfile(user);
    });
    ref.onDispose(sub.cancel);
    // Refresh token rejected: drop the driver session; the router sends the
    // driver back to the login screen.
    final expired = ref
        .watch(djangoBackendProvider)
        .session
        .sessionExpired
        .listen((_) => unawaited(_onSessionExpired()));
    ref.onDispose(expired.cancel);
    Future.microtask(_bootstrap);
    return const SessionState();
  }

  Future<void> _bootstrap() async {
    final user = ref.read(authRepositoryProvider).currentUser;
    if (user == null) {
      state = const SessionState(loading: false);
      return;
    }
    await _loadProfile(user);
  }

  Future<void> _loadProfile(AppUser user) async {
    try {
      final profile =
          await ref.read(profileRepositoryProvider).getById(user.id);
      state = SessionState(user: user, profile: profile, loading: false);
    } catch (e) {
      state = SessionState(
        user: user,
        loading: false,
        error: e is AppException ? e.message : ErrorMessages.generic,
      );
    }
  }

  Future<void> _onSessionExpired() async {
    try {
      await signOut();
    } catch (_) {}
    state = const SessionState(loading: false, error: ErrorMessages.session);
  }

  Future<void> refresh() async {
    final user = state.user;
    if (user != null) await _loadProfile(user);
  }

  Future<void> signIn(String email, String password) async {
    if (state.isGuestPassenger) {
      await signOut();
    }
    state = SessionState(user: state.user, profile: state.profile, loading: true);
    try {
      await ref
          .read(authRepositoryProvider)
          .signIn(email: email, password: password);
    } catch (_) {
      state = const SessionState(loading: false);
      rethrow;
    }
    final user = ref.read(authRepositoryProvider).currentUser;
    if (user != null) await _loadProfile(user);
  }

  Future<void> signUp({
    required String email,
    required String password,
    required String fullName,
    required AppRole role,
    String? phone,
  }) async {
    if (state.user != null) {
      await signOut();
    }
    state = const SessionState(loading: true);
    try {
      await ref.read(authRepositoryProvider).signUp(
            email: email,
            password: password,
            fullName: fullName,
            role: role,
            phone: phone,
          );
    } catch (_) {
      state = const SessionState(loading: false);
      rethrow;
    }
    final user = ref.read(authRepositoryProvider).currentUser;
    if (user == null) {
      state = const SessionState(loading: false);
      throw const AppException(ErrorMessages.signupFailed);
    }
    await _loadProfile(user);
  }

  Future<void>? _passengerInFlight;

  /// Creates or restores the invisible guest session (no visible login).
  /// Single-flight: callers during an initialization share the same Future, and
  /// an existing guest session is simply reused.
  Future<void> ensurePassengerSession() {
    if (state.user != null && state.isGuestPassenger) return Future<void>.value();
    return _passengerInFlight ??= _ensurePassengerSession().whenComplete(() {
      _passengerInFlight = null;
    });
  }

  Future<void> _ensurePassengerSession() async {
    if (state.isDriver) {
      await signOut();
    }
    await ref.read(authRepositoryProvider).signInAnonymously();
    final user = ref.read(authRepositoryProvider).currentUser;
    if (user == null) {
      throw const AppException(ErrorMessages.guestSessionFailed);
    }
    await _loadProfile(user);
  }

  Future<void> setRole(AppRole role) async {
    final user = state.user;
    if (user == null) return;
    final profile = await ref.read(profileRepositoryProvider).setRole(
          id: user.id,
          role: role,
        );
    state = SessionState(user: user, profile: profile, loading: false);
  }

  Future<void> signOut() async {
    await ref.read(driverRepositoryProvider).disposeWatch();
    await ref.read(passengerRepositoryProvider).disposeWatch();
    await ref.read(locationServiceProvider).stop();
    await ref.read(authRepositoryProvider).signOut();
    state = const SessionState(loading: false);
  }
}

final sessionProvider =
    NotifierProvider<SessionNotifier, SessionState>(SessionNotifier.new);
