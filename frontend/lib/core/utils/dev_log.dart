import 'package:flutter/foundation.dart';

/// Development diagnostics only; compiled out of release/profile behaviour.
void devLog(String message) {
  if (kDebugMode) debugPrint(message);
}
