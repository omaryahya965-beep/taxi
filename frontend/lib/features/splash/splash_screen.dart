import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants/app_strings.dart';
import '../../core/routing/app_router.dart';
import '../../core/theme/design_tokens.dart';
import '../../providers/auth_provider.dart';
import '../../providers/service_provider.dart';

class SplashScreen extends ConsumerStatefulWidget {
  const SplashScreen({
    super.key,
    this.delay = const Duration(milliseconds: 250),
  });

  final Duration delay;

  @override
  ConsumerState<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends ConsumerState<SplashScreen> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    if (widget.delay == Duration.zero) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _go());
    } else {
      _timer = Timer(widget.delay, _go);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _go() async {
    if (!mounted) return;
    final prefs = ref.read(sharedPreferencesProvider);
    final seen = prefs.getBool(StorageKeys.onboardingDone) ?? false;
    try {
      final routes = await ref
          .read(servicesListProvider.future)
          .timeout(const Duration(seconds: 3), onTimeout: () => []);
      await ref.read(selectedServiceProvider.notifier).loadSaved(routes);
      // Pre-warm route config cache
      unawaited(ref.read(routeConfigProvider.future));
    } catch (_) {}

    var guard = 0;
    while (ref.read(sessionProvider).loading && guard < 12) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      guard++;
      if (!mounted) return;
    }
    if (!mounted) return;
    if (!seen) {
      context.go(AppRoutes.onboarding);
      return;
    }
    context.go(AppRoutes.role);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        width: double.infinity,
        height: double.infinity,
        decoration: const BoxDecoration(
          gradient: AppDesignTokens.heroGradient,
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 96,
                height: 96,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: AppDesignTokens.br24,
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x33000000),
                      blurRadius: 20,
                      offset: Offset(0, 8),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.directions_bus_rounded,
                  size: 52,
                  color: AppDesignTokens.primaryTealDark,
                ),
              ),
              const SizedBox(height: 24),
              const Text(
                AppStrings.appName,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 28,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -0.5,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.15),
                  borderRadius: AppDesignTokens.brFull,
                ),
                // Shown before any line is chosen, so it names no line.
                child: const Text(
                  'خطوط السيرفس',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 36),
                child: Text(
                  AppStrings.tagline,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white70, fontSize: 14),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
