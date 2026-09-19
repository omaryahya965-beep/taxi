// "أنا جاي" (driver is coming): the client-side half. Not dispatch -- one nullable
// field on the waiting request, carried by ordinary realtime updates.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/errors/app_exception.dart';
import 'package:service_map/features/driver/widgets/approach_actions.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/driver_provider.dart';
import 'package:service_map/providers/map_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/services/map/map_models.dart';
import 'package:service_map/services/realtime/keyed_realtime_store.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';

import 'django/fakes.dart';

Map<String, dynamic> _req({String id = 'r1', String? driver, DateTime? updatedAt, double? lat = 31.905, double? lng = 35.197}) =>
    {
      ...requestJson(id: id, updatedAt: updatedAt, latitude: lat ?? 0, longitude: lng ?? 0),
      'approaching_driver_id': driver,
      'approaching_at': driver == null ? null : DateTime.now().toUtc().toIso8601String(),
      if (lat == null) 'latitude': null,
      if (lat == null) 'longitude': null,
    };

RealtimeMessage _updated(Map<String, dynamic> data) =>
    RealtimeMessage({'type': 'passenger_updated', 'topic': 'passengers', 'data': data});

Driver _driver(String id) {
  final now = DateTime.now().toUtc();
  return Driver(
    id: id,
    userId: 'u-$id',
    serviceId: 'svc-1',
    vehicleNumber: id,
    status: DriverStatus.available,
    availableSeats: 3,
    direction: Direction.aToB,
    latitude: 31.905,
    longitude: 35.197,
    lastSeen: now,
    createdAt: now,
    updatedAt: now,
  );
}

class _FakePassengerController extends PassengerController {
  _FakePassengerController(this.initial);
  final PassengerSession initial;
  @override
  PassengerSession build() => initial;
}

class _FakeDriverController extends DriverController {
  _FakeDriverController(this.initial, {this.failWith});
  final DriverSession initial;
  final AppException? failWith;
  final calls = <String>[];

  @override
  DriverSession build() => initial;

  @override
  Future<void> approachPassenger(String requestId) async {
    calls.add('approach $requestId');
    if (failWith != null) throw failWith!;
    state = state.copyWith(waiting: [
      for (final r in state.waiting)
        r.id == requestId
            ? DjangoMappers.passengerRequest(_req(id: r.id, driver: state.driver!.id))
            : r,
    ]);
  }

  @override
  Future<void> cancelApproach(String requestId) async {
    calls.add('cancel $requestId');
    state = state.copyWith(waiting: [
      for (final r in state.waiting) r.id == requestId ? DjangoMappers.passengerRequest(_req(id: r.id)) : r,
    ]);
  }
}

void main() {
  group('keyed store: the claim rides ordinary passenger_updated events', () {
    test('approach then release replaces only that entry, and never erases a known location', () {
      final store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
      final t0 = DateTime.now().toUtc();
      store.apply(_updated(_req(updatedAt: t0)));
      store.apply(_updated(_req(id: 'other', updatedAt: t0)));

      // Partition-wide event: location withheld, claim present.
      final claimed = _req(driver: 'drv-A', updatedAt: t0.add(const Duration(seconds: 1)), lat: null);
      expect(store.apply(_updated(claimed)), isTrue);
      final r = store.items['r1']!;
      expect(r.approachingDriverId, 'drv-A');
      expect(r.hasLocation, isTrue, reason: 'a withheld location must not erase the one we already have');
      expect(store.items['other']!.approachingDriverId, isNull);

      expect(store.apply(_updated(_req(updatedAt: t0.add(const Duration(seconds: 2))))), isTrue);
      expect(store.items['r1']!.approachingDriverId, isNull);
    });
  });

  group('markers', () {
    ProviderContainer container(Override o) {
      final c = ProviderContainer(overrides: [o]);
      addTearDown(c.dispose);
      return c;
    }

    test('passenger map: only the approaching driver gets the "coming" badge', () {
      final request = DjangoMappers.passengerRequest(_req(driver: 'drv-A'));
      final c = container(passengerControllerProvider.overrideWith(() => _FakePassengerController(PassengerSession(
            loading: false,
            userLocation: const LatLngPoint(31.905, 35.197),
            myRequest: request,
            drivers: [_driver('drv-A'), _driver('drv-B')],
          ))));
      final markers = c.read(passengerMarkersProvider);
      expect(markers.firstWhere((m) => m.id == 'drv-A').badge, MarkerBadge.coming);
      expect(markers.firstWhere((m) => m.id == 'drv-B').badge, isNull);
    });

    test('passenger map: no claim -> no badge (waiting again after release)', () {
      final c = container(passengerControllerProvider.overrideWith(() => _FakePassengerController(PassengerSession(
            loading: false,
            userLocation: const LatLngPoint(31.905, 35.197),
            myRequest: DjangoMappers.passengerRequest(_req()),
            drivers: [_driver('drv-A')],
          ))));
      expect(c.read(passengerMarkersProvider).where((m) => m.badge != null), isEmpty);
    });

    test('driver map: my claim is "mine", another driver\'s is "claimed", none is unbadged', () {
      final c = container(driverControllerProvider.overrideWith(() => _FakeDriverController(DriverSession(
            driver: _driver('drv-A'),
            liveGps: const LatLngPoint(31.905, 35.197),
            waiting: [
              DjangoMappers.passengerRequest(_req(id: 'p-mine', driver: 'drv-A')),
              DjangoMappers.passengerRequest(_req(id: 'p-other', driver: 'drv-B')),
              DjangoMappers.passengerRequest(_req(id: 'p-free')),
            ],
          ))));
      final markers = c.read(driverMarkersProvider);
      expect(markers.firstWhere((m) => m.id == 'p-mine').badge, MarkerBadge.mine);
      expect(markers.firstWhere((m) => m.id == 'p-other').badge, MarkerBadge.claimed);
      expect(markers.firstWhere((m) => m.id == 'p-free').badge, isNull);
    });
  });

  group('driver action area (ApproachActions)', () {
    Future<_FakeDriverController> pump(WidgetTester tester, DriverSession session, {AppException? failWith}) async {
      final controller = _FakeDriverController(session, failWith: failWith);
      await tester.pumpWidget(ProviderScope(
        overrides: [driverControllerProvider.overrideWith(() => controller)],
        child: const MaterialApp(home: Scaffold(body: ApproachActions(requestId: 'p1'))),
      ));
      return controller;
    }

    DriverSession session({String? claimedBy, bool alsoHeadingElsewhere = false}) => DriverSession(
          driver: _driver('drv-A'),
          waiting: [
            DjangoMappers.passengerRequest(_req(id: 'p1', driver: claimedBy)),
            if (alsoHeadingElsewhere) DjangoMappers.passengerRequest(_req(id: 'p2', driver: 'drv-A')),
          ],
        );

    testWidgets('free passenger: "أنا جاي" claims, then the button becomes "إلغاء التوجه"', (tester) async {
      final c = await pump(tester, session());
      expect(find.text('أنا جاي'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('approach')));
      await tester.pumpAndSettle();
      expect(c.calls, ['approach p1']);
      expect(find.text('إلغاء التوجه'), findsOneWidget);
      expect(find.text('متجه إليه'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('cancel-approach')));
      await tester.pumpAndSettle();
      expect(c.calls, ['approach p1', 'cancel p1']);
      expect(find.text('أنا جاي'), findsOneWidget);
    });

    testWidgets('another driver already claimed: no action, just "سائق متجه إليه"', (tester) async {
      await pump(tester, session(claimedBy: 'drv-B'));
      expect(find.text('سائق متجه إليه'), findsOneWidget);
      expect(find.text('أنا جاي'), findsNothing);
      expect(find.byKey(const ValueKey('approach')), findsNothing);
    });

    testWidgets('already heading to another passenger: no second claim offered', (tester) async {
      await pump(tester, session(alsoHeadingElsewhere: true));
      expect(find.text('أنت متجه لراكب آخر'), findsOneWidget);
      expect(find.byKey(const ValueKey('approach')), findsNothing);
    });

    testWidgets('a server conflict shows its Arabic message and changes nothing', (tester) async {
      final c = await pump(
        tester,
        session(),
        failWith: const AppException('هناك سائق آخر متجه لهذا الراكب', code: 'request_already_approached'),
      );
      await tester.tap(find.byKey(const ValueKey('approach')));
      await tester.pumpAndSettle();
      expect(c.calls, ['approach p1']);
      expect(find.text('هناك سائق آخر متجه لهذا الراكب'), findsOneWidget);
      expect(find.text('أنا جاي'), findsOneWidget);
    });
  });
}
