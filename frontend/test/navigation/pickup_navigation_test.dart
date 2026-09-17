import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/network/api_exception.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/auth_provider.dart';
import 'package:service_map/providers/driver_provider.dart';
import 'package:service_map/providers/map_lines_provider.dart';
import 'package:service_map/providers/map_provider.dart';
import 'package:service_map/providers/pickup_navigation_provider.dart';
import 'package:service_map/services/map/map_models.dart';
import 'package:service_map/services/map/osm_map_view.dart';

import 'navigation_fakes.dart';

class Harness {
  Harness({DriverSession? initial}) {
    driver = FakeDriverController(initial ?? driverSession());
    container = ProviderContainer(overrides: [
      driverControllerProvider.overrideWith(() => driver),
      navigationRepositoryProvider.overrideWithValue(repo),
      navigationClockProvider.overrideWithValue(() => now),
    ]);
    // Keep the navigation controller alive like the dashboard does.
    container.listen(pickupNavigationProvider, (_, _) {}, fireImmediately: true);
  }

  late final FakeDriverController driver;
  final repo = FakeNavigationRepository();
  late final ProviderContainer container;
  DateTime now = DateTime(2026, 1, 1, 12);

  PickupNavigationState get nav => container.read(pickupNavigationProvider);
  PickupNavigationController get navController => container.read(pickupNavigationProvider.notifier);

  void dispose() => container.dispose();
}

void main() {
  test('acknowledging switches the driver into navigation mode and fetches a route', () async {
    final h = Harness();
    addTearDown(h.dispose);
    expect(h.nav.active, isFalse);
    final fitBefore = h.nav.fitToken;

    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()]));
    await settle();

    expect(h.nav.active, isTrue);
    expect(h.nav.target!.requestId, 'req-1');
    expect(h.nav.target!.destination, passengerPoint);
    expect(h.repo.calls, ['req-1']);
    expect(h.driver.syncCalls, 1, reason: 'fresh server position before routing');
    expect(h.nav.route!.distanceM, 1300);
    expect(h.nav.fitToken, fitBefore + 2, reason: 'fit on start and again when the first route arrives');
    expect(h.nav.following, isFalse);
  });

  test("requests acknowledged by another driver never start navigation", () async {
    final h = Harness();
    addTearDown(h.dispose);
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest(by: 'someone-else')]));
    await settle();
    expect(h.nav.active, isFalse);
    expect(h.repo.calls, isEmpty);
  });

  test('pickup route renders as a strong navigation line; service route is untouched', () async {
    final h = Harness();
    addTearDown(h.dispose);
    expect(h.container.read(driverPickupLinesProvider), isEmpty);

    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()]));
    await settle();

    final lines = h.container.read(driverPickupLinesProvider);
    expect(lines, hasLength(1));
    expect(lines.single.style, MapLineStyle.pickupNavigation);
    expect(lines.single.points.first, MapLatLng(driverStart.latitude, driverStart.longitude));
    expect(lines.single.points.last, MapLatLng(passengerPoint.latitude, passengerPoint.longitude));
    // Same list instance while the route is unchanged (render cache hit).
    expect(identical(h.container.read(driverPickupLinesProvider).single.points, lines.single.points), isTrue);

    final polyline = styledPolyline(lines.single);
    final servicePolyline = styledPolyline(MapLine(id: 's', points: lines.single.points, style: MapLineStyle.serviceRoute));
    expect(polyline.strokeWidth, greaterThan(servicePolyline.strokeWidth));
    expect(polyline.color, isNot(servicePolyline.color));
  });

  test('routing failure keeps the acknowledged state and shows a straight fallback', () async {
    final h = Harness();
    addTearDown(h.dispose);
    h.repo.outcomes.add((_) => routingDown());

    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()]));
    await settle();

    expect(h.nav.active, isTrue, reason: 'routing failure never ends navigation');
    expect(h.nav.routingFailed, isTrue);
    expect(h.navController.retryPending, isTrue, reason: 'controlled backoff retry scheduled');
    final lines = h.container.read(driverPickupLinesProvider);
    expect(lines.single.style, MapLineStyle.pickupFallback);
    expect(lines.single.points, hasLength(2));
  });

  test('non-retryable routing errors do not retry', () async {
    final h = Harness();
    addTearDown(h.dispose);
    h.repo.outcomes.add((_) => const ApiException('x', code: 'request_not_found', statusCode: 404));
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()]));
    await settle();
    expect(h.navController.retryPending, isFalse);
  });

  test('reroute only when thresholds are crossed', () async {
    final h = Harness();
    addTearDown(h.dispose);
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()]));
    await settle();
    expect(h.repo.calls, hasLength(1));

    // Small move along the route, 30 s later: keep the current route.
    h.now = h.now.add(const Duration(seconds: 30));
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()], gps: const LatLngPoint(31.905, 35.1905)));
    await settle();
    expect(h.repo.calls, hasLength(1));

    // Off the route but within the minimum interval of the last attempt.
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()], gps: const LatLngPoint(31.9062, 35.1905)));
    await settle();
    h.now = h.now.add(const Duration(seconds: 2));
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()], gps: const LatLngPoint(31.9063, 35.1905)));
    await settle();
    expect(h.repo.calls, hasLength(2), reason: 'first off-route fix rerouted; next one throttled');

    // Many GPS fixes in a row do not produce routing calls.
    for (var i = 0; i < 20; i++) {
      h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()], gps: LatLngPoint(31.9063, 35.1905 + i * 0.00001)));
    }
    await settle();
    expect(h.repo.calls, hasLength(2));
  });

  test('terminal state clears navigation, route and late responses', () async {
    final h = Harness();
    addTearDown(h.dispose);
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()]));
    await settle();
    expect(h.nav.route, isNotNull);

    // Reroute in flight when the request is picked up / cancelled / expired.
    h.repo.gate = Completer<void>();
    h.now = h.now.add(const Duration(seconds: 30));
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()], gps: const LatLngPoint(31.907, 35.19)));
    await settle();
    expect(h.repo.calls, hasLength(2));

    h.driver.emit(driverSession()); // request removed from the realtime store
    await settle();
    expect(h.nav.active, isFalse);
    expect(h.nav.route, isNull);
    expect(h.container.read(driverPickupLinesProvider), isEmpty);

    h.repo.gate!.complete();
    await settle();
    expect(h.nav.active, isFalse, reason: 'late route for a finished request is discarded');
    expect(h.nav.route, isNull);

    // No routing after the end, whatever the GPS does.
    h.now = h.now.add(const Duration(minutes: 5));
    h.driver.emit(driverSession(gps: const LatLngPoint(31.95, 35.25)));
    await settle();
    expect(h.repo.calls, hasLength(2));
  });

  test('camera: follow after recenter, stop on manual gesture, reset for a new target', () async {
    final h = Harness();
    addTearDown(h.dispose);
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest()]));
    await settle();
    expect(h.nav.following, isFalse, reason: 'navigation starts by framing, not following');

    h.navController.follow();
    expect(h.nav.following, isTrue);
    h.navController.stopFollowing();
    expect(h.nav.following, isFalse);

    h.navController.follow();
    h.driver.emit(driverSession(acknowledged: [acknowledgedRequest(id: 'req-2')]));
    await settle();
    expect(h.nav.target!.requestId, 'req-2');
    expect(h.nav.following, isFalse);
  });

  test('driver marker moves with GPS and carries heading', () {
    final driver = FakeDriverController(driverSession(heading: 90));
    final container = ProviderContainer(overrides: [driverControllerProvider.overrideWith(() => driver)]);
    addTearDown(container.dispose);

    var self = container.read(driverMarkersProvider).singleWhere((m) => m.kind == MapMarkerKind.driverSelf);
    expect(self.position, MapLatLng(driverStart.latitude, driverStart.longitude));
    expect(self.heading, 90);

    driver.emit(driverSession(gps: const LatLngPoint(31.9061, 35.1911), heading: 45));
    self = container.read(driverMarkersProvider).singleWhere((m) => m.kind == MapMarkerKind.driverSelf);
    expect(self.position, const MapLatLng(31.9061, 35.1911));
    expect(self.heading, 45);
  });

  testWidgets('vehicle marker rotates with heading', (tester) async {
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: MapMarkerIcon(
          marker: MapMarkerData(id: 'me', position: MapLatLng(31.9, 35.2), kind: MapMarkerKind.driverSelf, heading: 90),
        ),
      ),
    ));
    final rotation = tester.widget<Transform>(find.byKey(const ValueKey('heading-arrow')));
    // 90° → quarter turn: the transform's x axis maps onto y.
    expect(rotation.transform.storage[1], closeTo(1.0, 1e-6));

    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: MapMarkerIcon(
          marker: MapMarkerData(id: 'me', position: MapLatLng(31.9, 35.2), kind: MapMarkerKind.driverSelf),
        ),
      ),
    ));
    expect(find.byKey(const ValueKey('heading-arrow')), findsNothing, reason: 'no rotation without a heading');
  });
}
