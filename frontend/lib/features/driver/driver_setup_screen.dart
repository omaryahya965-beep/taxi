import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/errors/app_exception.dart';
import '../../core/constants/app_strings.dart';
import '../../core/routing/app_router.dart';
import '../../providers/driver_provider.dart';
import '../../providers/service_provider.dart';

class DriverSetupScreen extends ConsumerStatefulWidget {
  const DriverSetupScreen({super.key});

  @override
  ConsumerState<DriverSetupScreen> createState() => _DriverSetupScreenState();
}

class _DriverSetupScreenState extends ConsumerState<DriverSetupScreen> {
  final _vehicle = TextEditingController();
  int _seats = 4;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _vehicle.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_vehicle.text.trim().isEmpty) {
      setState(() => _error = ErrorMessages.vehicleRequired);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(driverControllerProvider.notifier).setup(
            vehicleNumber: _vehicle.text,
            seats: _seats,
          );
      if (mounted) context.go(AppRoutes.driver);
    } catch (e) {
      setState(() => _error = e is AppException ? e.message : ErrorMessages.generic);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final service = ref.watch(selectedServiceProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('إعداد السائق')),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            Text(service?.displayNameAr ?? AppStrings.routeName),
            const SizedBox(height: 16),
            TextField(
              controller: _vehicle,
              decoration:
                  const InputDecoration(labelText: AppStrings.vehicleNumber),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                const Text(AppStrings.availableSeats),
                const Spacer(),
                IconButton(
                  onPressed: () =>
                      setState(() => _seats = (_seats - 1).clamp(0, 20)),
                  icon: const Icon(Icons.remove_circle_outline),
                ),
                Text('$_seats',
                    style: const TextStyle(
                        fontSize: 20, fontWeight: FontWeight.w800)),
                IconButton(
                  onPressed: () =>
                      setState(() => _seats = (_seats + 1).clamp(0, 20)),
                  icon: const Icon(Icons.add_circle_outline),
                ),
              ],
            ),
            if (_error != null)
              Text(_error!, style: const TextStyle(color: Colors.red)),
            const Spacer(),
            ElevatedButton(
              onPressed: _busy ? null : _save,
              child: Text(_busy ? AppStrings.loading : 'متابعة'),
            ),
          ],
        ),
      ),
    );
  }
}
