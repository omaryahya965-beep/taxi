import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:service_map/core/config/env.dart';
import 'package:service_map/core/constants/app_strings.dart';
import 'package:service_map/core/routing/app_router.dart';
import 'package:service_map/features/auth/login_screen.dart';
import 'package:service_map/features/legal/about_screen.dart';
import 'package:service_map/features/legal/privacy_screen.dart';
import 'package:service_map/features/legal/terms_screen.dart';
import 'package:service_map/providers/auth_provider.dart';

import 'django/fakes.dart';
import 'package:service_map/app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('splash cancels delay and shows Arabic name without pending timers',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appConfigProvider.overrideWithValue(const AppConfig()),
          djangoBackendProvider.overrideWithValue(await offlineBackend()),
          sharedPreferencesProvider.overrideWithValue(prefs),
        ],
        child: const ServiceMapApp(),
      ),
    );
    await tester.pump();
    expect(find.text(AppStrings.appName), findsWidgets);
    await tester.pump(const Duration(milliseconds: 1400));
    await tester.pump();
  });

  testWidgets('login shows privacy terms and about links', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final router = GoRouter(
      initialLocation: AppRoutes.login,
      routes: [
        GoRoute(
          path: AppRoutes.login,
          builder: (_, _) => const LoginScreen(),
        ),
        GoRoute(
          path: AppRoutes.privacy,
          builder: (_, _) => const PrivacyScreen(),
        ),
        GoRoute(
          path: AppRoutes.terms,
          builder: (_, _) => const TermsScreen(),
        ),
        GoRoute(
          path: AppRoutes.about,
          builder: (_, _) => const AboutScreen(),
        ),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appConfigProvider.overrideWithValue(const AppConfig()),
          djangoBackendProvider.overrideWithValue(await offlineBackend()),
          sharedPreferencesProvider.overrideWithValue(prefs),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(AppStrings.driverLoginTitle), findsOneWidget);
    expect(find.text(AppStrings.privacy), findsWidgets);
    expect(find.text(AppStrings.terms), findsWidgets);
    expect(find.text(AppStrings.about), findsWidgets);
  });
}
