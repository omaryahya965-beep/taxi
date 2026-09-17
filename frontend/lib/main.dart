import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'core/config/env.dart';
import 'providers/auth_provider.dart';
import 'repositories/django/django_backend.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  try {
    await dotenv.load(fileName: '.env', isOptional: true);
  } catch (_) {}
  Env.attachDotenvReader(
    (key) => dotenv.isInitialized ? (dotenv.env[key] ?? '') : '',
  );

  final config = AppConfig.fromEnv();
  // Restores persisted driver tokens / guest session before the first frame.
  final backend = await DjangoBackend.create(config);
  final prefs = await SharedPreferences.getInstance();

  runApp(
    ProviderScope(
      overrides: [
        appConfigProvider.overrideWithValue(config),
        sharedPreferencesProvider.overrideWithValue(prefs),
        djangoBackendProvider.overrideWithValue(backend),
      ],
      child: const ServiceMapApp(),
    ),
  );
}
