import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/auth/forgot_password_screen.dart';
import '../../features/auth/login_screen.dart';
import '../../features/auth/signup_screen.dart';
import '../../features/driver/driver_dashboard_screen.dart';
import '../../features/driver/driver_setup_screen.dart';
import '../../features/legal/about_screen.dart';
import '../../features/legal/privacy_screen.dart';
import '../../features/legal/terms_screen.dart';
import '../../features/onboarding/onboarding_screen.dart';
import '../../features/passenger/passenger_dashboard_screen.dart';
import '../../features/role_selection/role_selection_screen.dart';
import '../../features/service_selection/service_selection_screen.dart';
import '../../features/splash/splash_screen.dart';
import '../../providers/auth_provider.dart';
import '../../providers/service_provider.dart';

class AppRoutes {
  static const splash = '/';
  static const onboarding = '/onboarding';
  static const login = '/login';
  static const signup = '/signup';
  static const forgot = '/forgot';
  static const role = '/role';
  static const service = '/service';
  static const passenger = '/passenger';
  static const driverSetup = '/driver-setup';
  static const driver = '/driver';
  static const privacy = '/privacy';
  static const terms = '/terms';
  static const about = '/about';
}

final routerProvider = Provider<GoRouter>((ref) {
  final refresh = _RouterRefresh(ref);
  return GoRouter(
    initialLocation: AppRoutes.splash,
    refreshListenable: refresh,
    // Driver screens need a driver session; after a rejected refresh token the
    // session is cleared and this sends the driver back to login.
    redirect: (context, state) {
      final location = state.matchedLocation;
      final driverArea =
          location == AppRoutes.driver || location == AppRoutes.driverSetup;
      if (driverArea) {
        final session = ref.read(sessionProvider);
        if (session.loading) return null;
        if (!(session.isAuthenticated && session.isDriver)) {
          return AppRoutes.login;
        }
      }
      // No map without a line: every service-scoped screen derives its
      // geometry, snapshot and realtime partition from the selected Service,
      // so entering one with no selection (or right after clearing it) always
      // goes through the selection screen instead.
      final mapArea = driverArea || location == AppRoutes.passenger;
      if (mapArea && ref.read(selectedServiceProvider) == null) {
        return AppRoutes.service;
      }
      return null;
    },
    routes: [
      GoRoute(
        path: AppRoutes.splash,
        pageBuilder: (context, state) => _fast(const SplashScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.onboarding,
        pageBuilder: (context, state) => _fast(const OnboardingScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.login,
        pageBuilder: (context, state) => _fast(const LoginScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.signup,
        pageBuilder: (context, state) => _fast(const SignupScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.forgot,
        pageBuilder: (context, state) =>
            _fast(const ForgotPasswordScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.role,
        pageBuilder: (context, state) =>
            _fast(const RoleSelectionScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.service,
        pageBuilder: (context, state) =>
            _fast(const ServiceSelectionScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.passenger,
        pageBuilder: (context, state) =>
            _fast(const PassengerDashboardScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.driverSetup,
        pageBuilder: (context, state) =>
            _fast(const DriverSetupScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.driver,
        pageBuilder: (context, state) =>
            _fast(const DriverDashboardScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.privacy,
        pageBuilder: (context, state) => _fast(const PrivacyScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.terms,
        pageBuilder: (context, state) => _fast(const TermsScreen(), state),
      ),
      GoRoute(
        path: AppRoutes.about,
        pageBuilder: (context, state) => _fast(const AboutScreen(), state),
      ),
    ],
  );
});

class _RouterRefresh extends ChangeNotifier {
  _RouterRefresh(this.ref) {
    ref.listen(sessionProvider, (_, _) => notifyListeners());
    ref.listen(selectedServiceProvider, (_, _) => notifyListeners());
  }
  final Ref ref;
}

CustomTransitionPage<void> _fast(Widget child, GoRouterState state) {
  return CustomTransitionPage<void>(
    key: state.pageKey,
    child: child,
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    transitionsBuilder: (context, animation, secondaryAnimation, child) =>
        child,
  );
}
