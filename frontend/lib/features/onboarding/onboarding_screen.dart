import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants/app_strings.dart';
import '../../core/routing/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../providers/auth_provider.dart';

class OnboardingScreen extends ConsumerWidget {
  const OnboardingScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    const items = [
      (Icons.map_outlined, AppStrings.onboarding1),
      (Icons.event_seat_outlined, AppStrings.onboarding2),
      (Icons.hail, AppStrings.onboarding3),
    ];
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            children: [
              const SizedBox(height: 24),
              const Text(
                AppStrings.appName,
                style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w800,
                  color: AppColors.navy,
                ),
              ),
              const SizedBox(height: 32),
              for (final item in items)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: Card(
                    child: ListTile(
                      leading: CircleAvatar(
                        backgroundColor: AppColors.navy,
                        child: Icon(item.$1, color: Colors.white),
                      ),
                      title: Text(item.$2),
                    ),
                  ),
                ),
              const Spacer(),
              ElevatedButton(
                onPressed: () async {
                  await ref
                      .read(sharedPreferencesProvider)
                      .setBool(StorageKeys.onboardingDone, true);
                  if (context.mounted) context.go(AppRoutes.role);
                },
                child: const Text(AppStrings.startNow),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
