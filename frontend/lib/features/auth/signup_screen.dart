import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants/app_strings.dart';
import '../../core/errors/app_exception.dart';
import '../../core/routing/app_router.dart';
import '../../core/utils/validators.dart';
import '../../models/enums.dart';
import '../../providers/auth_provider.dart';
import '../../providers/service_provider.dart';
import '../../shared/error_states/error_view.dart';
import '../../shared/widgets/legal_links.dart';

class SignupScreen extends ConsumerStatefulWidget {
  const SignupScreen({super.key});

  @override
  ConsumerState<SignupScreen> createState() => _SignupScreenState();
}

class _SignupScreenState extends ConsumerState<SignupScreen> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _email = TextEditingController();
  final _phone = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    _email.dispose();
    _phone.dispose();
    _password.dispose();
    _confirm.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(sessionProvider.notifier).signUp(
            email: _email.text,
            password: _password.text,
            fullName: _name.text,
            role: AppRole.driver,
            phone: _phone.text,
          );
      if (!mounted) return;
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
        _error = e is AppException ? e.message : ErrorMessages.signupFailed;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text(AppStrings.driverSignupTitle)),
      body: Form(
        key: _form,
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: ErrorView(message: _error!),
              ),
            TextFormField(
              controller: _name,
              decoration: const InputDecoration(labelText: AppStrings.fullName),
              validator: Validators.name,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _email,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(labelText: AppStrings.email),
              validator: Validators.email,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _phone,
              keyboardType: TextInputType.phone,
              decoration:
                  const InputDecoration(labelText: AppStrings.phoneOptional),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _password,
              obscureText: true,
              decoration: const InputDecoration(labelText: AppStrings.password),
              validator: Validators.password,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _confirm,
              obscureText: true,
              decoration:
                  const InputDecoration(labelText: AppStrings.confirmPassword),
              validator: (v) =>
                  v != _password.text ? ErrorMessages.passwordMismatch : null,
            ),
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: _busy ? null : _submit,
              child: Text(_busy ? AppStrings.loading : AppStrings.signup),
            ),
            TextButton(
              onPressed: () => context.go(AppRoutes.login),
              child: const Text(AppStrings.login),
            ),
            const LegalFooter(),
          ],
        ),
      ),
    );
  }
}
