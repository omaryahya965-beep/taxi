import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:service_map/app.dart';
import 'package:service_map/core/config/env.dart';
import 'package:service_map/core/constants/app_strings.dart';
import 'package:service_map/providers/auth_provider.dart';

import 'django/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('splash shows Arabic app name', (tester) async {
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

  testWidgets('after onboarding splash opens role selection without passenger login',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      StorageKeys.onboardingDone: true,
    });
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
    await tester.pump(const Duration(milliseconds: 1400));
    await tester.pumpAndSettle();
    expect(find.text(AppStrings.whoAreYou), findsWidgets);
    expect(find.text(AppStrings.passenger), findsWidgets);
    expect(find.text(AppStrings.driver), findsWidgets);
    expect(find.text(AppStrings.guestHint), findsWidgets);
    expect(find.text(AppStrings.email), findsNothing);
    expect(find.text(AppStrings.driverLoginTitle), findsNothing);
  });
}
