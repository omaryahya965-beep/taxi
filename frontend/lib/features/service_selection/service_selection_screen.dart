import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/errors/app_exception.dart';
import '../../core/constants/app_strings.dart';
import '../../core/routing/app_router.dart';
import '../../core/theme/design_tokens.dart';
import '../../models/enums.dart';
import '../../models/profile.dart';
import '../../providers/auth_provider.dart';
import '../../providers/driver_provider.dart';
import '../../providers/passenger_provider.dart';
import '../../providers/service_provider.dart';
import '../../shared/empty_states/empty_view.dart';
import '../../shared/error_states/error_view.dart';
import '../../shared/loading/loading_view.dart';

class ServiceSelectionScreen extends ConsumerWidget {
  const ServiceSelectionScreen({super.key});

  Future<void> _selectRoute(
    BuildContext context,
    WidgetRef ref,
    ServiceRoute route,
    Direction direction,
  ) async {
    // The direction travels with the line: on a line change the controllers
    // tear down the old line and re-hydrate on this exact partition, so
    // setting it separately afterwards would race with that reset.
    final previousId = ref.read(selectedServiceProvider)?.id;
    await ref
        .read(selectedServiceProvider.notifier)
        .select(route, direction: direction);
    if (!context.mounted) return;

    final role = ref.read(sessionProvider).profile?.role;
    final isDriver = role == AppRole.driver;
    if (previousId == route.id) {
      // Same line, only the direction changed: no controller reset happened,
      // so the partition still has to be switched explicitly.
      if (isDriver) {
        unawaited(
          ref.read(driverControllerProvider.notifier).setDirection(direction),
        );
      } else {
        ref.read(passengerControllerProvider.notifier).setDirection(direction);
      }
    }
    context.go(isDriver ? AppRoutes.driver : AppRoutes.passenger);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(servicesListProvider);

    return Scaffold(
      backgroundColor: AppDesignTokens.surfaceMuted,
      appBar: AppBar(
        title: const Text(
          AppStrings.selectRoute,
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: AppDesignTokens.textPrimary,
          ),
        ),
        backgroundColor: AppDesignTokens.surface,
        elevation: 0,
        centerTitle: true,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(color: AppDesignTokens.border, height: 1),
        ),
      ),
      body: async.when(
        loading: () => const LoadingView(),
        error: (e, _) => ErrorView(
          message: e is AppException ? e.message : ErrorMessages.network,
          onRetry: () => ref.refresh(servicesListProvider),
        ),
        data: (routes) {
          if (routes.isEmpty) {
            return const EmptyView(message: 'لا توجد مسارات سيرفس متاحة حالياً');
          }

          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 540),
              child: ListView.builder(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppDesignTokens.space16,
                  vertical: AppDesignTokens.space20,
                ),
                itemCount: routes.length,
                itemBuilder: (context, i) {
                  final route = routes[i];
                  return Container(
                    margin: const EdgeInsets.only(bottom: AppDesignTokens.space16),
                    padding: const EdgeInsets.all(AppDesignTokens.space20),
                    decoration: AppDesignTokens.cardDecoration(
                      borderRadius: AppDesignTokens.br20,
                      shadows: AppDesignTokens.cardShadow,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Route Header
                        Row(
                          children: [
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                color: AppDesignTokens.primaryLight,
                                borderRadius: AppDesignTokens.br12,
                              ),
                              child: const Icon(
                                Icons.alt_route_rounded,
                                color: AppDesignTokens.primaryAccent,
                                size: 24,
                              ),
                            ),
                            const SizedBox(width: AppDesignTokens.space12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    route.displayNameAr,
                                    style: const TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.bold,
                                      color: AppDesignTokens.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${route.fromAreaAr} ↔ ${route.displayToAreaAr}',
                                    style: const TextStyle(
                                      fontSize: 13,
                                      color: AppDesignTokens.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),

                        const Padding(
                          padding: EdgeInsets.symmetric(
                              vertical: AppDesignTokens.space16),
                          child: Divider(
                            height: 1,
                            thickness: 1,
                            color: AppDesignTokens.border,
                          ),
                        ),

                        const Text(
                          'اختر اتجاه خط السير للانتقال للخريطة:',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: AppDesignTokens.textSecondary,
                          ),
                        ),
                        const SizedBox(height: AppDesignTokens.space12),

                        // Two Direction Choice Buttons
                        Row(
                          children: [
                            Expanded(
                              child: SizedBox(
                                height: AppDesignTokens.secondaryButtonHeight,
                                child: ElevatedButton.icon(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor:
                                        AppDesignTokens.primaryAccent,
                                    foregroundColor: Colors.white,
                                    elevation: 0,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: AppDesignTokens.br12,
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8),
                                  ),
                                  icon: const Icon(Icons.arrow_forward_rounded,
                                      size: 16),
                                  label: Text(
                                    '${route.fromAreaAr} ← ${route.displayToAreaAr}',
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.bold,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  onPressed: () => _selectRoute(
                                    context,
                                    ref,
                                    route,
                                    Direction.aToB,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: AppDesignTokens.space8),
                            Expanded(
                              child: SizedBox(
                                height: AppDesignTokens.secondaryButtonHeight,
                                child: OutlinedButton.icon(
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor:
                                        AppDesignTokens.primaryBlue,
                                    side: const BorderSide(
                                      color: AppDesignTokens.primaryAccent,
                                      width: 1.2,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: AppDesignTokens.br12,
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8),
                                  ),
                                  icon: const Icon(Icons.arrow_back_rounded,
                                      size: 16),
                                  label: Text(
                                    '${route.displayToAreaAr} ← ${route.fromAreaAr}',
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.bold,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  onPressed: () => _selectRoute(
                                    context,
                                    ref,
                                    route,
                                    Direction.bToA,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }
}
