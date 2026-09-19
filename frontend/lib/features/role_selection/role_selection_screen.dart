import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants/app_strings.dart';
import '../../core/errors/app_exception.dart';
import '../../core/routing/app_router.dart';
import '../../core/theme/design_tokens.dart';
import '../../providers/auth_provider.dart';
import '../../providers/service_provider.dart';
import '../../shared/widgets/legal_links.dart';

class RoleSelectionScreen extends ConsumerStatefulWidget {
  const RoleSelectionScreen({super.key});

  @override
  ConsumerState<RoleSelectionScreen> createState() =>
      _RoleSelectionScreenState();
}

class _RoleSelectionScreenState extends ConsumerState<RoleSelectionScreen> {
  bool _busy = false;
  String? _error;

  Future<void> _ensureRouteLoaded() async {
    try {
      final routes = await ref
          .read(servicesListProvider.future)
          .timeout(const Duration(seconds: 3), onTimeout: () => []);
      await ref.read(selectedServiceProvider.notifier).loadSaved(routes);
    } catch (_) {}
  }

  Future<void> _choosePassenger() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(sessionProvider.notifier).ensurePassengerSession();
      await _ensureRouteLoaded();
      // With more than one line open, the passenger picks the line (and its
      // direction) before any map is shown -- see SelectedServiceNotifier.
      final target = ref.read(selectedServiceProvider) == null
          ? AppRoutes.service
          : AppRoutes.passenger;
      if (mounted) context.go(target);
    } catch (e) {
      setState(() {
        _error =
            e is AppException ? e.message : ErrorMessages.guestSessionFailed;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseDriver() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (ref.read(sessionProvider).isGuestPassenger) {
        await ref.read(sessionProvider.notifier).signOut();
      }
      await _ensureRouteLoaded();
      final session = ref.read(sessionProvider);
      if (session.isDriver && session.isAuthenticated) {
        final target = ref.read(selectedServiceProvider) == null
            ? AppRoutes.service
            : AppRoutes.driver;
        if (mounted) context.go(target);
        return;
      }
      if (mounted) context.go(AppRoutes.login);
    } catch (e) {
      setState(() {
        _error = e is AppException ? e.message : ErrorMessages.generic;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesignTokens.surfaceMuted,
      appBar: AppBar(
        title: const Text(AppStrings.whoAreYou),
        backgroundColor: Colors.transparent,
        elevation: 0,
        foregroundColor: AppDesignTokens.textPrimary,
        actions: const [LegalMenuButton()],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints:
                const BoxConstraints(maxWidth: AppDesignTokens.maxCardWidth),
            child: ListView(
              padding: const EdgeInsets.symmetric(
                horizontal: AppDesignTokens.space24,
                vertical: AppDesignTokens.space12,
              ),
              children: [
                // Branding Header
                Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppDesignTokens.space16,
                      vertical: AppDesignTokens.space8,
                    ),
                    decoration: BoxDecoration(
                      color: AppDesignTokens.primaryLight,
                      borderRadius: AppDesignTokens.brFull,
                      border: Border.all(
                        color: AppDesignTokens.primaryAccent.withValues(alpha: 0.3),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: const [
                        Icon(
                          Icons.alt_route_rounded,
                          size: 16,
                          color: AppDesignTokens.primaryTealDark,
                        ),
                        SizedBox(width: 6),
                        // The role is chosen before the line, so this names
                        // no line: see SelectedServiceNotifier.
                        Text(
                          'خطوط السيرفس',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: AppDesignTokens.primaryTealDark,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: AppDesignTokens.space20),

                // Main Title
                const Text(
                  AppStrings.whoAreYou,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w900,
                    color: AppDesignTokens.textPrimary,
                    letterSpacing: -0.5,
                  ),
                ),
                const SizedBox(height: AppDesignTokens.space8),
                const Text(
                  AppStrings.guestHint,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14,
                    color: AppDesignTokens.textSecondary,
                  ),
                ),
                const SizedBox(height: AppDesignTokens.space24),

                if (_error != null)
                  Container(
                    margin: const EdgeInsets.only(bottom: AppDesignTokens.space16),
                    padding: const EdgeInsets.all(AppDesignTokens.space12),
                    decoration: BoxDecoration(
                      color: AppDesignTokens.errorBg,
                      borderRadius: AppDesignTokens.br12,
                      border: Border.all(color: AppDesignTokens.error.withValues(alpha: 0.3)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.error_outline_rounded,
                            size: 20, color: AppDesignTokens.error),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _error!,
                            style: const TextStyle(
                              color: AppDesignTokens.error,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),

                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(bottom: AppDesignTokens.space16),
                    child: LinearProgressIndicator(
                      color: AppDesignTokens.primaryAccent,
                    ),
                  ),

                // Passenger Card
                _ModernRoleCard(
                  icon: Icons.person_rounded,
                  title: AppStrings.passenger,
                  subtitle: AppStrings.passengerHint,
                  badgeText: 'بدون تسجيل دخول',
                  badgeColor: AppDesignTokens.primaryLight,
                  badgeTextColor: AppDesignTokens.primaryTealDark,
                  accentColor: AppDesignTokens.primaryTealDark,
                  onTap: _busy ? null : _choosePassenger,
                ),

                const SizedBox(height: AppDesignTokens.space16),

                // Driver Card
                _ModernRoleCard(
                  icon: Icons.directions_bus_rounded,
                  title: AppStrings.driver,
                  subtitle: AppStrings.driverHint,
                  badgeText: 'تسجيل دخول السائق',
                  badgeColor: AppDesignTokens.waitingBg,
                  badgeTextColor: AppDesignTokens.waiting,
                  accentColor: AppDesignTokens.primaryAccent,
                  onTap: _busy ? null : _chooseDriver,
                ),

                const SizedBox(height: AppDesignTokens.space32),
                const LegalFooter(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ModernRoleCard extends StatelessWidget {
  const _ModernRoleCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.badgeText,
    required this.badgeColor,
    required this.badgeTextColor,
    required this.accentColor,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String badgeText;
  final Color badgeColor;
  final Color badgeTextColor;
  final Color accentColor;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: AppDesignTokens.br24,
        splashColor: accentColor.withValues(alpha: 0.1),
        highlightColor: accentColor.withValues(alpha: 0.05),
        child: Ink(
          width: double.infinity,
          padding: const EdgeInsets.all(AppDesignTokens.space20),
          decoration: AppDesignTokens.cardDecoration(
            borderRadius: AppDesignTokens.br24,
            shadows: AppDesignTokens.cardShadow,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Container(
                    width: 52,
                    height: 52,
                    decoration: BoxDecoration(
                      color: accentColor.withValues(alpha: 0.12),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(icon, color: accentColor, size: 28),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppDesignTokens.space12,
                      vertical: AppDesignTokens.space4,
                    ),
                    decoration: BoxDecoration(
                      color: badgeColor,
                      borderRadius: AppDesignTokens.br12,
                    ),
                    child: Text(
                      badgeText,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: badgeTextColor,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppDesignTokens.space16),
              Text(
                title,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: AppDesignTokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppDesignTokens.space6),
              Text(
                subtitle,
                style: const TextStyle(
                  fontSize: 14,
                  color: AppDesignTokens.textSecondary,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: AppDesignTokens.space12),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Text(
                    'متابعة',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      color: accentColor,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    Icons.arrow_back_rounded,
                    size: 16,
                    color: accentColor,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
