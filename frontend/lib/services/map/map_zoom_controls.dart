import 'package:flutter/material.dart';

import '../../core/constants/app_strings.dart';
import '../../core/theme/app_colors.dart';
import 'map_controller.dart';

class MapZoomControls extends StatelessWidget {
  const MapZoomControls({super.key, required this.controller});

  final MapController? controller;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.white,
      elevation: 2,
      borderRadius: BorderRadius.circular(10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: AppStrings.zoomIn,
            visualDensity: VisualDensity.compact,
            onPressed: controller == null
                ? null
                : () => controller!.zoomBy(1),
            icon: const Icon(Icons.add, color: AppColors.navy),
          ),
          const SizedBox(
            width: 28,
            child: Divider(height: 1),
          ),
          IconButton(
            tooltip: AppStrings.zoomOut,
            visualDensity: VisualDensity.compact,
            onPressed: controller == null
                ? null
                : () => controller!.zoomBy(-1),
            icon: const Icon(Icons.remove, color: AppColors.navy),
          ),
        ],
      ),
    );
  }
}
