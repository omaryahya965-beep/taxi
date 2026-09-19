import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/app_exception.dart';
import '../../../core/theme/design_tokens.dart';
import '../../../providers/driver_provider.dart';

/// The whole "أنا جاي" UI: the action area inside the existing passenger
/// bottom sheet -- no new screen or workflow. It reads the passenger's
/// *current* state from the driver's keyed realtime list, so if another driver
/// claims the passenger while the sheet is open, the action turns into
/// "سائق متجه إليه" by itself. The claim is server-confirmed: the button only
/// shows a local loading state, and rejections (another driver first, already
/// heading to someone else, ...) surface the server's Arabic message.
class ApproachActions extends ConsumerStatefulWidget {
  const ApproachActions({super.key, required this.requestId});

  final String requestId;

  @override
  ConsumerState<ApproachActions> createState() => _ApproachActionsState();
}

class _ApproachActionsState extends ConsumerState<ApproachActions> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e is AppException ? e.message : 'تعذر تنفيذ العملية. حاول ثانية'),
            backgroundColor: AppDesignTokens.error,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.requestId;
    final view = ref.watch(driverControllerProvider.select((s) {
      String? approaching;
      var present = false;
      var heading = false;
      for (final r in s.waiting) {
        if (r.id == id) {
          present = true;
          approaching = r.approachingDriverId;
        } else if (s.driver != null && r.approachingDriverId == s.driver!.id) {
          heading = true; // already heading to a different passenger
        }
      }
      return (present: present, approaching: approaching, myId: s.driver?.id, headingElsewhere: heading);
    }));
    final notifier = ref.read(driverControllerProvider.notifier);

    if (!view.present) {
      return const _Note('الراكب لم يعد بانتظار سيرفس');
    }
    if (view.approaching != null && view.approaching == view.myId) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _Note('متجه إليه', color: AppDesignTokens.acknowledged),
          const SizedBox(height: AppDesignTokens.space8),
          OutlinedButton(
            key: const ValueKey('cancel-approach'),
            onPressed: _busy ? null : () => _run(() => notifier.cancelApproach(id)),
            child: _busy ? const _Spinner() : const Text('إلغاء التوجه'),
          ),
        ],
      );
    }
    if (view.approaching != null) {
      return const _Note('سائق متجه إليه');
    }
    if (view.headingElsewhere) {
      return const _Note('أنت متجه لراكب آخر');
    }
    return ElevatedButton(
      key: const ValueKey('approach'),
      onPressed: _busy ? null : () => _run(() => notifier.approachPassenger(id)),
      child: _busy ? const _Spinner() : const Text('أنا جاي'),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text, {this.color = AppDesignTokens.textSecondary});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: color),
      );
}

class _Spinner extends StatelessWidget {
  const _Spinner();

  @override
  Widget build(BuildContext context) => const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2));
}
