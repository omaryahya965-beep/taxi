import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants/app_strings.dart';
import '../../core/routing/app_router.dart';
import '../../core/theme/app_colors.dart';

class LegalLinks extends StatelessWidget {
  const LegalLinks({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final buttons = [
      TextButton(
        onPressed: () => context.push(AppRoutes.privacy),
        child: const Text(AppStrings.privacy),
      ),
      TextButton(
        onPressed: () => context.push(AppRoutes.terms),
        child: const Text(AppStrings.terms),
      ),
      TextButton(
        onPressed: () => context.push(AppRoutes.about),
        child: const Text(AppStrings.about),
      ),
    ];
    if (compact) {
      return Wrap(
        alignment: WrapAlignment.center,
        children: buttons,
      );
    }
    return Column(
      children: [
        const Divider(),
        ...buttons,
      ],
    );
  }
}

class LegalMenuButton extends StatelessWidget {
  const LegalMenuButton({super.key});

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      tooltip: AppStrings.about,
      icon: const Icon(Icons.info_outline),
      onSelected: (value) {
        switch (value) {
          case 'privacy':
            context.push(AppRoutes.privacy);
          case 'terms':
            context.push(AppRoutes.terms);
          case 'about':
            context.push(AppRoutes.about);
        }
      },
      itemBuilder: (context) => const [
        PopupMenuItem(value: 'privacy', child: Text(AppStrings.privacy)),
        PopupMenuItem(value: 'terms', child: Text(AppStrings.terms)),
        PopupMenuItem(value: 'about', child: Text(AppStrings.about)),
      ],
    );
  }
}

class LegalFooter extends StatelessWidget {
  const LegalFooter({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: 4,
        children: [
          TextButton(
            onPressed: () => context.push(AppRoutes.privacy),
            child: const Text(
              AppStrings.privacy,
              style: TextStyle(color: AppColors.muted, fontSize: 13),
            ),
          ),
          TextButton(
            onPressed: () => context.push(AppRoutes.terms),
            child: const Text(
              AppStrings.terms,
              style: TextStyle(color: AppColors.muted, fontSize: 13),
            ),
          ),
          TextButton(
            onPressed: () => context.push(AppRoutes.about),
            child: const Text(
              AppStrings.about,
              style: TextStyle(color: AppColors.muted, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}
