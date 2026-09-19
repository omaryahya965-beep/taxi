import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants/app_strings.dart';
import '../../core/errors/app_exception.dart';
import '../../core/routing/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/utils/validators.dart';
import '../../models/enums.dart';
import '../../providers/auth_provider.dart';
import '../../providers/service_provider.dart';
import '../../shared/error_states/error_view.dart';
import '../../shared/widgets/legal_links.dart';

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _form = GlobalKey<FormState>();
  final _email = TextEditingController();
  final _password = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(sessionProvider.notifier).signIn(
            _email.text,
            _password.text,
          );
      if (!mounted) return;
      final session = ref.read(sessionProvider);
      if (session.profile?.role == AppRole.passenger) {
        await ref.read(sessionProvider.notifier).signOut();
        setState(() {
          _error = ErrorMessages.driverLoginRequired;
        });
        return;
      }
      if (session.profile?.role == null) {
        await ref.read(sessionProvider.notifier).setRole(AppRole.driver);
      }
      try {
        final routes = await ref
            .read(servicesListProvider.future)
            .timeout(const Duration(seconds: 3), onTimeout: () => []);
        await ref.read(selectedServiceProvider.notifier).loadSaved(routes);
      } catch (_) {}
      // The line (and its direction) is chosen before the map whenever more
      // than one line is open -- see SelectedServiceNotifier.
      final target = ref.read(selectedServiceProvider) == null
          ? AppRoutes.service
          : AppRoutes.driver;
      if (mounted) context.go(target);
    } catch (e) {
      setState(() {
        _error = e is AppException ? e.message : ErrorMessages.loginFailed;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(AppStrings.driverLoginTitle),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => context.go(AppRoutes.role),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          const Text(
            AppStrings.appName,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w800,
              color: AppColors.navy,
            ),
          ),
          const SizedBox(height: 24),
          if (_error != null) ErrorView(message: _error!),
          Form(
            key: _form,
            child: Column(
              children: [
                TextFormField(
                  controller: _email,
                  keyboardType: TextInputType.emailAddress,
                  decoration: const InputDecoration(labelText: AppStrings.email),
                  validator: Validators.email,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _password,
                  obscureText: true,
                  decoration:
                      const InputDecoration(labelText: AppStrings.password),
                  validator: Validators.password,
                ),
                const SizedBox(height: 20),
                ElevatedButton(
                  onPressed: _busy ? null : _submit,
                  child: _busy
                      ? const CircularProgressIndicator(color: Colors.white)
                      : const Text(AppStrings.login),
                ),
                TextButton(
                  onPressed: () => context.go(AppRoutes.signup),
                  child: const Text(AppStrings.signup),
                ),
                TextButton(
                  onPressed: () => context.go(AppRoutes.forgot),
                  child: const Text(AppStrings.forgotPassword),
                ),
              ],
            ),
          ),
          const LegalFooter(),
        ],
      ),
    );
  }
}
