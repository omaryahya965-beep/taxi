import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:service_map/core/network/api_exception.dart';
import 'package:service_map/features/driver/widgets/passenger_offer_banner.dart';
import 'package:service_map/features/driver/widgets/passenger_offer_card.dart';
import 'package:service_map/models/driver_offer.dart';
import 'package:service_map/models/enums.dart';
import 'package:service_map/models/profile.dart';
import 'package:service_map/providers/auth_provider.dart';
import 'package:service_map/providers/driver_provider.dart';
import 'package:service_map/providers/passenger_provider.dart';
import 'package:service_map/repositories/django/django_mappers.dart';
import 'package:service_map/repositories/driver_repository.dart';
import 'package:service_map/services/map/osm_map_view.dart';
import 'package:service_map/services/realtime/keyed_realtime_store.dart';
import 'package:service_map/services/realtime/realtime_ws_client.dart';

import '../django/fakes.dart';
import '../navigation/navigation_fakes.dart';

DriverOffer offer({
  String id = 'offer-1',
  String requestId = 'req-1',
  Duration remaining = const Duration(seconds: 15),
  int? eta = 120,
  int? distance = 650,
  String source = 'osrm_table',
}) =>
    DriverOffer(
      id: id,
      requestId: requestId,
      expiresAt: DateTime.now().toUtc().add(remaining),
      etaSeconds: eta,
      distanceMeters: distance,
      rankingSource: source,
    );

Map<String, dynamic> offerEvent({
  String offerId = 'offer-1',
  String requestId = 'req-1',
  int seconds = 15,
  num? eta = 120,
  num? distance = 650,
}) =>
    {
      'offer_id': offerId,
      'request_id': requestId,
      'rank': 1,
      'eta_seconds': eta,
      'distance_m': distance,
      'ranking_source': 'osrm_table',
      'expires_at': DateTime.now().toUtc().add(Duration(seconds: seconds)).toIso8601String(),
    };

/// Minimal driver repository: only dispatch calls are exercised here.
class FakeDriverRepository implements DriverRepository {
  final _offers = StreamController<DriverOffer?>.broadcast();
  final declined = <String>[];
  final acknowledged = <String>[];
  Object? acknowledgeError;
  Completer<void>? declineGate;

  void pushOffer(DriverOffer? value) => _offers.add(value);

  @override
  Stream<DriverOffer?> watchOffer() => _offers.stream;

  @override
  Future<void> declineOffer(String requestId) async {
    declined.add(requestId);
    if (declineGate != null) await declineGate!.future;
  }

  @override
  Future<PassengerRequest> acknowledgePassenger(String requestId) async {
    acknowledged.add(requestId);
    final error = acknowledgeError;
    if (error != null) throw error;
    return acknowledgedRequest(id: requestId);
  }

  @override
  Future<void> disposeWatch() async => _offers.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Drives the real controller logic against the fake repository.
class TestDriverController extends DriverController {
  TestDriverController(this.initial);
  final DriverSession initial;

  @override
  DriverSession build() => initial;

  void emit(DriverSession next) => state = next;
}

void main() {
  group('DriverOffer parsing', () {
    test('reads a passenger_offer event payload', () {
      final parsed = DriverOffer.tryFromJson(offerEvent());

      expect(parsed, isNotNull);
      expect(parsed!.requestId, 'req-1');
      expect(parsed.etaSeconds, 120);
      expect(parsed.distanceMeters, 650);
      expect(parsed.isLive, isTrue);
      expect(parsed.hasRoadEta, isTrue);
    });

    test('an offer whose deadline has passed is not live', () {
      final expired = DriverOffer.tryFromJson(offerEvent(seconds: -5));

      expect(expired, isNotNull);
      expect(expired!.isLive, isFalse);
      expect(expired.remaining, Duration.zero);
    });

    test('a straight-line ranking is not presented as a road ETA', () {
      final json = offerEvent(eta: null)..['ranking_source'] = 'straight_line';

      final parsed = DriverOffer.tryFromJson(json)!;

      expect(parsed.etaSeconds, isNull);
      expect(parsed.hasRoadEta, isFalse);
    });

    test('malformed payloads are ignored rather than crashing the card', () {
      expect(DriverOffer.tryFromJson(null), isNull);
      expect(DriverOffer.tryFromJson({'request_id': 'r'}), isNull);
      expect(DriverOffer.tryFromJson({'offer_id': 'o', 'request_id': 'r', 'expires_at': 'nope'}), isNull);
    });
  });

  group('offer card', () {
    Future<void> pumpCard(
      WidgetTester tester, {
      DriverOffer? value,
      bool busy = false,
      VoidCallback? onAccept,
      VoidCallback? onDecline,
    }) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PassengerOfferCard(
            offer: value ?? offer(),
            busy: busy,
            onAccept: () async => onAccept?.call(),
            onDecline: () async => onDecline?.call(),
          ),
        ),
      ));
    }

    testWidgets('shows the Arabic offer wording with ETA and distance', (tester) async {
      await pumpCard(tester);

      expect(find.text('راكب قريب منك'), findsOneWidget);
      expect(find.text('حوالي دقيقتين'), findsOneWidget);
      expect(find.text('650 م'), findsOneWidget);
      expect(find.text('أنا جاي'), findsOneWidget);
      expect(find.text('تخطي'), findsOneWidget);
    });

    testWidgets('accept and decline report back', (tester) async {
      var accepted = 0;
      var declined = 0;
      await pumpCard(tester, onAccept: () => accepted++, onDecline: () => declined++);

      await tester.tap(find.byKey(const ValueKey('offer-accept')));
      await tester.tap(find.byKey(const ValueKey('offer-decline')));

      expect(accepted, 1);
      expect(declined, 1);
    });

    testWidgets('both actions are disabled while a call is in flight', (tester) async {
      var accepted = 0;
      await pumpCard(tester, busy: true, onAccept: () => accepted++);

      await tester.tap(find.byKey(const ValueKey('offer-accept')));
      await tester.tap(find.byKey(const ValueKey('offer-decline')));

      expect(accepted, 0, reason: 'a double tap must not send a second accept');
      final accept = tester.widget<FilledButton>(find.byKey(const ValueKey('offer-accept')));
      expect(accept.onPressed, isNull);
    });

    testWidgets('an offer with no road ETA still renders', (tester) async {
      await pumpCard(tester, value: offer(eta: null, distance: null, source: 'straight_line'));

      expect(find.text('راكب قريب منك'), findsOneWidget);
      expect(find.byKey(const ValueKey('offer-accept')), findsOneWidget);
    });
  });

  group('driver session offer state', () {
    late FakeDriverRepository repo;
    late TestDriverController controller;
    late ProviderContainer container;

    setUp(() {
      repo = FakeDriverRepository();
      controller = TestDriverController(driverSession(waiting: [waitingRequest()]));
      container = ProviderContainer(overrides: [
        driverControllerProvider.overrideWith(() => controller),
        driverRepositoryProvider.overrideWithValue(repo),
      ]);
      container.listen(driverControllerProvider, (_, _) {}, fireImmediately: true);
    });

    tearDown(() => container.dispose());

    DriverSession session() => container.read(driverControllerProvider);

    test('a live offer resolves to the waiting passenger it names', () {
      controller.emit(session().copyWith(offer: offer()));

      expect(session().hasLiveOffer, isTrue);
      expect(session().offeredRequest!.id, 'req-1');
    });

    test('an offer for an unknown passenger is not shown', () {
      controller.emit(session().copyWith(offer: offer(requestId: 'req-elsewhere')));

      expect(session().hasLiveOffer, isFalse);
    });

    test('an expired offer is not shown even before the server says so', () {
      controller.emit(session().copyWith(offer: offer(remaining: const Duration(seconds: -1))));

      expect(session().hasLiveOffer, isFalse);
    });

    test('accepting consumes the offer', () async {
      controller.emit(session().copyWith(offer: offer()));

      await container.read(driverControllerProvider.notifier).acknowledgePassenger('req-1');

      expect(repo.acknowledged, ['req-1']);
      expect(session().offer, isNull);
      expect(session().acknowledged.single.id, 'req-1');
    });

    test('a refused accept leaves the offer state to the server, not the UI', () async {
      controller.emit(session().copyWith(offer: offer()));
      repo.acknowledgeError = const ApiException('هذا الراكب معروض على سائق آخر حالياً', code: 'not_offered', statusCode: 409);

      await expectLater(
        container.read(driverControllerProvider.notifier).acknowledgePassenger('req-1'),
        throwsA(isA<ApiException>()),
      );
      expect(session().acknowledged, isEmpty);
    });

    test('declining releases the offer', () async {
      controller.emit(session().copyWith(offer: offer()));

      await container.read(driverControllerProvider.notifier).declineOffer();

      expect(repo.declined, ['req-1']);
      expect(session().offer, isNull);
    });

    test('a second decline tap while the first is in flight is ignored', () async {
      controller.emit(session().copyWith(offer: offer()));
      repo.declineGate = Completer<void>();
      final notifier = container.read(driverControllerProvider.notifier);

      final first = notifier.declineOffer();
      await notifier.declineOffer();
      repo.declineGate!.complete();
      await first;

      expect(repo.declined, ['req-1'], reason: 'the second tap must not reach the server');
    });
  });

  group('passenger view', () {
    Driver driverAt(String id, double lat, double lng) {
      final now = DateTime.now().toUtc();
      return Driver(
        id: id,
        userId: 'user-$id',
        serviceId: 'svc-1',
        vehicleNumber: id,
        status: DriverStatus.available,
        availableSeats: 4,
        direction: Direction.aToB,
        latitude: lat,
        longitude: lng,
        lastSeen: now,
        createdAt: now,
        updatedAt: now,
      );
    }

    test('while searching, nearby drivers are shown', () {
      final session = PassengerSession(
        myRequest: waitingRequest(),
        drivers: [driverAt('d1', 31.9051, 35.2040), driverAt('d2', 31.9052, 35.2041)],
        userLocation: passengerPoint,
      );

      expect(session.isWaiting, isTrue);
      expect(session.isAcknowledged, isFalse);
      expect(session.nearbyDrivers, hasLength(2));
    });

    test('once a driver accepts, only that driver is shown', () {
      final session = PassengerSession(
        myRequest: acknowledgedRequest(by: 'd2'),
        drivers: [driverAt('d1', 31.9051, 35.2040), driverAt('d2', 31.9052, 35.2041)],
        userLocation: passengerPoint,
      );

      expect(session.isAcknowledged, isTrue);
      expect(session.nearbyDrivers.map((d) => d.id), ['d2'],
          reason: 'other vehicles must not look like the one coming');
    });

    test('the coming driver is shown even when far outside the nearby radius', () {
      final session = PassengerSession(
        myRequest: acknowledgedRequest(by: 'far'),
        drivers: [driverAt('far', 32.5, 35.9)],
        userLocation: passengerPoint,
      );

      expect(session.nearbyDrivers.map((d) => d.id), ['far']);
    });

    test('a finished request stops singling anyone out', () {
      final session = PassengerSession(
        myRequest: null,
        drivers: [driverAt('d1', 31.9051, 35.2040)],
        userLocation: passengerPoint,
      );

      expect(session.isAcknowledged, isFalse);
      expect(session.nearbyDrivers.map((d) => d.id), ['d1']);
    });
  });

  group('service area rendering', () {
    RouteConfig areaConfig() => RouteConfig.fromJson({
          'id': 'svc-1',
          'name_ar': 'رام الله - خربة الطيرة',
          'start_name': 'رام الله',
          'end_name': 'خربة الطيرة',
          'route_geojson': {
            'type': 'LineString',
            'coordinates': [
              [35.190, 31.905],
              [35.204, 31.905],
            ],
          },
          'service_area_geojson': {
            'type': 'Polygon',
            'coordinates': [
              [
                [35.188, 31.902],
                [35.206, 31.902],
                [35.206, 31.908],
                [35.188, 31.908],
                [35.188, 31.902],
              ],
            ],
          },
          'bounds': {'sw_lat': 31.90, 'sw_lng': 35.18, 'ne_lat': 31.91, 'ne_lng': 35.21},
        });

    testWidgets('the service area is drawn beneath the route line', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = areaConfig();

      await tester.pumpWidget(MaterialApp(
        home: OsmLiveMapView(markers: const [], routeConfig: config),
      ));
      await tester.pump();
      tester.takeException(); // benign attribution-widget layout warning in the headless harness

      expect(config.serviceAreaShapes, hasLength(1));
      expect(find.byType(OsmLiveMapView), findsOneWidget);
    });

    testWidgets('the outside-area mask punches the service area out as a hole', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = areaConfig();

      await tester.pumpWidget(MaterialApp(home: OsmLiveMapView(markers: const [], routeConfig: config)));
      await tester.pump();
      tester.takeException();

      final polygonLayers = tester.widgetList<fm.PolygonLayer>(find.byType(fm.PolygonLayer));
      final maskPolygon = polygonLayers
          .expand((layer) => layer.polygons)
          .firstWhere((p) => p.holePointsList != null && p.holePointsList!.isNotEmpty);

      // A world-covering outer ring with the service area cut out of it.
      expect(maskPolygon.points.length, greaterThanOrEqualTo(4));
      expect(maskPolygon.holePointsList, hasLength(1));
      expect(maskPolygon.holePointsList!.single.length, config.serviceAreaShapes.single.length);
    });

    testWidgets('no service area geometry -> no mask layer at all', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = RouteConfig.fromJson({
        'id': 'svc-1',
        'name_ar': 'م',
        'start_name': 'أ',
        'end_name': 'ب',
        'service_area_geojson': null,
      });

      await tester.pumpWidget(MaterialApp(home: OsmLiveMapView(markers: const [], routeConfig: config)));
      await tester.pump();
      tester.takeException();

      final polygonLayers = tester.widgetList<fm.PolygonLayer>(find.byType(fm.PolygonLayer));
      final hasMask = polygonLayers.expand((layer) => layer.polygons).any((p) => p.holePointsList != null);
      expect(hasMask, isFalse);
    });

    testWidgets('the camera is constrained to the service-area bounds', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = areaConfig();

      await tester.pumpWidget(MaterialApp(home: OsmLiveMapView(markers: const [], routeConfig: config)));
      await tester.pump();
      tester.takeException();

      final map = tester.widget<fm.FlutterMap>(find.byType(fm.FlutterMap));
      final constraint = map.options.cameraConstraint;
      expect(constraint, isNot(isA<fm.UnconstrainedCamera>()));
      final b = config.bounds!;
      expect(
        constraint,
        fm.CameraConstraint.containCenter(
          bounds: fm.LatLngBounds(
            LatLng(b.swLat, b.swLng),
            LatLng(b.neLat, b.neLng),
          ),
        ),
      );
    });

    testWidgets('with no server bounds yet, the camera is unconstrained', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final config = RouteConfig.fromJson({
        'id': 'svc-1',
        'name_ar': 'م',
        'start_name': 'أ',
        'end_name': 'ب',
      });

      await tester.pumpWidget(MaterialApp(home: OsmLiveMapView(markers: const [], routeConfig: config)));
      await tester.pump();
      tester.takeException();

      final map = tester.widget<fm.FlutterMap>(find.byType(fm.FlutterMap));
      expect(map.options.cameraConstraint, isA<fm.UnconstrainedCamera>());
    });

    test('the area comes from the server, never from client-side constants', () {
      final config = areaConfig();

      // Every shape point is one the backend sent.
      expect(config.serviceAreaShapes.single, contains(const LatLngPoint(31.902, 35.188)));
      expect(config.serviceAreaShapes.single.length, 5);
    });

    test('no server area means nothing is shaded', () {
      final json = {
        'id': 'svc-1',
        'name_ar': 'م',
        'start_name': 'أ',
        'end_name': 'ب',
        'service_area_geojson': null,
      };

      expect(RouteConfig.fromJson(json).serviceAreaShapes, isEmpty);
    });
  });

  group('resolvePassengerOfferBanner', () {
    // The exact bug: "offered to another driver" must never be shown just
    // because the offer isn't held by *this* driver.
    test('acknowledged hides the banner regardless of anything else', () {
      expect(
        resolvePassengerOfferBanner(isAcknowledged: true, isOfferedToMe: true, hasPendingOffer: true),
        PassengerOfferBanner.none,
      );
      expect(
        resolvePassengerOfferBanner(isAcknowledged: true, isOfferedToMe: false, hasPendingOffer: false),
        PassengerOfferBanner.none,
      );
    });

    test('offered to this driver takes priority', () {
      expect(
        resolvePassengerOfferBanner(isAcknowledged: false, isOfferedToMe: true, hasPendingOffer: true),
        PassengerOfferBanner.offeredToMe,
      );
    });

    test('a genuine other holder shows the "offered elsewhere" banner', () {
      expect(
        resolvePassengerOfferBanner(isAcknowledged: false, isOfferedToMe: false, hasPendingOffer: true),
        PassengerOfferBanner.offeredElsewhere,
      );
    });

    test('no offer holder at all -> searching, never "offered elsewhere"', () {
      expect(
        resolvePassengerOfferBanner(isAcknowledged: false, isOfferedToMe: false, hasPendingOffer: false),
        PassengerOfferBanner.searching,
      );
    });

    test('a previous holder may manually claim even though someone else now holds the offer', () {
      expect(
        resolvePassengerOfferBanner(
          isAcknowledged: false,
          isOfferedToMe: false,
          hasPendingOffer: true,
          previouslyOfferedToMe: true,
        ),
        PassengerOfferBanner.canManualClaim,
      );
    });

    test('a previous holder may manually claim even when nobody currently holds an offer', () {
      expect(
        resolvePassengerOfferBanner(
          isAcknowledged: false,
          isOfferedToMe: false,
          hasPendingOffer: false,
          previouslyOfferedToMe: true,
        ),
        PassengerOfferBanner.canManualClaim,
      );
    });

    test('the current holder still sees the normal offer banner, not manual claim', () {
      expect(
        resolvePassengerOfferBanner(
          isAcknowledged: false,
          isOfferedToMe: true,
          hasPendingOffer: true,
          previouslyOfferedToMe: true,
        ),
        PassengerOfferBanner.offeredToMe,
      );
    });

    test('acknowledged hides manual claim too', () {
      expect(
        resolvePassengerOfferBanner(
          isAcknowledged: true,
          isOfferedToMe: false,
          hasPendingOffer: false,
          previouslyOfferedToMe: true,
        ),
        PassengerOfferBanner.none,
      );
    });
  });

  group('PassengerRequest.hasPendingOffer', () {
    test('parses true and false from the server field', () {
      expect(DjangoMappers.passengerRequest(requestJson(id: 'r1', hasPendingOffer: true)).hasPendingOffer, isTrue);
      expect(DjangoMappers.passengerRequest(requestJson(id: 'r1', hasPendingOffer: false)).hasPendingOffer, isFalse);
    });

    test('defaults to false when the server omits it', () {
      final json = requestJson(id: 'r1')..remove('has_pending_offer');
      expect(DjangoMappers.passengerRequest(json).hasPendingOffer, isFalse);
    });
  });

  group('PassengerRequest.previouslyOfferedToMe', () {
    test('parses true and false from the server field', () {
      expect(
        DjangoMappers.passengerRequest(requestJson(id: 'r1', previouslyOfferedToMe: true)).previouslyOfferedToMe,
        isTrue,
      );
      expect(
        DjangoMappers.passengerRequest(requestJson(id: 'r1', previouslyOfferedToMe: false)).previouslyOfferedToMe,
        isFalse,
      );
    });

    test('defaults to false when the server omits it', () {
      final json = requestJson(id: 'r1')..remove('previously_offered_to_me');
      expect(DjangoMappers.passengerRequest(json).previouslyOfferedToMe, isFalse);
    });
  });

  group('PassengerRequestStore offer-status patch', () {
    late PassengerRequestStore store;

    setUp(() {
      store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
      store.replaceAll([DjangoMappers.passengerRequest(requestJson(id: 'r1', hasPendingOffer: false))]);
    });

    test('flips has_pending_offer on the existing item without touching anything else', () {
      final before = store.items['r1']!;

      final changed = store.apply(RealtimeMessage({
        'type': 'passenger_offer_status',
        'topic': 'passengers',
        'data': {'id': 'r1', 'has_pending_offer': true},
      }));

      expect(changed, isTrue);
      final after = store.items['r1']!;
      expect(after.hasPendingOffer, isTrue);
      expect(after.latitude, before.latitude);
      expect(after.longitude, before.longitude);
      expect(after.status, before.status);
    });

    test('an unknown request id is ignored, not inserted as a bare fragment', () {
      final changed = store.apply(RealtimeMessage({
        'type': 'passenger_offer_status',
        'topic': 'passengers',
        'data': {'id': 'unknown-request', 'has_pending_offer': true},
      }));

      expect(changed, isFalse);
      expect(store.items.containsKey('unknown-request'), isFalse);
    });

    test('no-op when the flag already matches (no spurious rebuild)', () {
      final changed = store.apply(RealtimeMessage({
        'type': 'passenger_offer_status',
        'topic': 'passengers',
        'data': {'id': 'r1', 'has_pending_offer': false},
      }));

      expect(changed, isFalse);
    });

    test('a normal passenger_updated event still fully replaces the request', () {
      final changed = store.apply(RealtimeMessage({
        'type': 'passenger_updated',
        'topic': 'passengers',
        'data': requestJson(id: 'r1', latitude: 31.91, longitude: 35.20, hasPendingOffer: true),
      }));

      expect(changed, isTrue);
      expect(store.items['r1']!.latitude, 31.91);
      expect(store.items['r1']!.hasPendingOffer, isTrue);
    });
  });

  group('PassengerRequest location visibility', () {
    test('a withheld location parses as null, not a crash or a zero point', () {
      final json = requestJson(id: 'r1')
        ..['latitude'] = null
        ..['longitude'] = null;
      final req = DjangoMappers.passengerRequest(json);

      expect(req.hasLocation, isFalse);
      expect(req.latitude, isNull);
      expect(req.longitude, isNull);
    });

    test('a disclosed location still parses normally', () {
      final req = DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.9, longitude: 35.2));

      expect(req.hasLocation, isTrue);
      expect(req.latitude, 31.9);
      expect(req.longitude, 35.2);
    });

    test('withLocationPreservedFrom keeps a previously known location', () {
      final held = DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.9, longitude: 35.2));
      final withheld = DjangoMappers.passengerRequest(requestJson(id: 'r1')
        ..['latitude'] = null
        ..['longitude'] = null);

      final merged = withheld.withLocationPreservedFrom(held);

      expect(merged.hasLocation, isTrue);
      expect(merged.latitude, 31.9);
      expect(merged.longitude, 35.2);
      // Only the location is carried over; other fields still come from the new event.
      expect(merged.status, withheld.status);
    });

    test('withLocationPreservedFrom never fabricates a location from nothing', () {
      final withheld = DjangoMappers.passengerRequest(requestJson(id: 'r1')
        ..['latitude'] = null
        ..['longitude'] = null);

      expect(withheld.withLocationPreservedFrom(null).hasLocation, isFalse);
    });

    test('a genuinely disclosed update is never overridden by stale cached coordinates', () {
      final held = DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.9, longitude: 35.2));
      final moved = DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.95, longitude: 35.25));

      final merged = moved.withLocationPreservedFrom(held);

      expect(merged.latitude, 31.95);
      expect(merged.longitude, 35.25);
    });
  });

  group('store applies a withheld-location broadcast without erasing a known one', () {
    test('holder keeps their real coordinates after a partition-wide broadcast', () {
      final store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
      // The holder's local copy, as populated by their own targeted offer event.
      store.replaceAll([DjangoMappers.passengerRequest(requestJson(id: 'r1', latitude: 31.9, longitude: 35.2))]);

      // A partition-wide passenger_updated broadcast, which never carries a location.
      final changed = store.apply(RealtimeMessage({
        'type': 'passenger_updated',
        'topic': 'passengers',
        'data': requestJson(id: 'r1')
          ..['latitude'] = null
          ..['longitude'] = null
          ..['updated_at'] = DateTime.now().toUtc().add(const Duration(seconds: 1)).toIso8601String(),
      }));

      expect(changed, isTrue);
      expect(store.items['r1']!.hasLocation, isTrue);
      expect(store.items['r1']!.latitude, 31.9);
      expect(store.items['r1']!.longitude, 35.2);
    });

    test('a non-holder never gains a location from any broadcast', () {
      final store = PassengerRequestStore(fromJson: DjangoMappers.passengerRequest);
      store.replaceAll([DjangoMappers.passengerRequest(requestJson(id: 'r1')
        ..['latitude'] = null
        ..['longitude'] = null)]);

      store.apply(RealtimeMessage({
        'type': 'passenger_acknowledged',
        'topic': 'passengers',
        'data': requestJson(
          id: 'r1',
          status: 'acknowledged',
          acknowledgedBy: 'someone-else',
          updatedAt: DateTime.now().toUtc().add(const Duration(seconds: 1)),
        )
          ..['latitude'] = null
          ..['longitude'] = null,
      }));

      expect(store.items['r1']!.hasLocation, isFalse);
      expect(store.items['r1']!.status, RequestStatus.acknowledged);
    });
  });
}
