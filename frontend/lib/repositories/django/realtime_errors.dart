import 'dart:async';

import '../../core/constants/app_strings.dart';
import '../../core/errors/app_exception.dart';
import '../../services/realtime/realtime_ws_client.dart';

/// Forward a snapshot/realtime failure to a watch stream as an [AppException].
void addRealtimeError<T>(StreamController<T> controller, Object error) {
  if (controller.isClosed) return;
  controller.addError(
    error is AppException
        ? error
        : const AppException(ErrorMessages.network, code: AppErrorCodes.network),
  );
}

/// Surface connection state changes that the UI shows as banners.
void addStatusError<T>(StreamController<T> controller, RealtimeConnectionStatus status) {
  if (controller.isClosed) return;
  switch (status) {
    case RealtimeConnectionStatus.reconnecting:
      controller.addError(
        const AppException(AppStrings.reconnecting, code: AppErrorCodes.reconnecting),
      );
    case RealtimeConnectionStatus.unauthorized:
      controller.addError(
        const AppException(ErrorMessages.session, code: AppErrorCodes.sessionExpired),
      );
    default:
      break;
  }
}
