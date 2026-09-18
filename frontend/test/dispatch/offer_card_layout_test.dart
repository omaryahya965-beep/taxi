import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:service_map/core/theme/app_theme.dart';
import 'package:service_map/core/theme/design_tokens.dart';
import 'package:service_map/features/driver/widgets/passenger_offer_card.dart';
import 'package:service_map/models/driver_offer.dart';

/// Reproduces the driver dashboard's real constraint context around the offer
/// card: a bottom-anchored Positioned (left+right+bottom, so width is tight
/// but height is unbounded) inside a Stack, then Center > ConstrainedBox >
/// Material > Container > Column(mainAxisSize: min).
///
/// Uses the app's real [AppTheme.light], not the MaterialApp default theme:
/// the bug this file guards against (`OutlinedButtonThemeData.minimumSize`
/// set to `Size.fromHeight(...)`, i.e. infinite width) only exists in the
/// app's own theme. An earlier version of this file used the default theme
/// and passed even with the bug present -- it never exercised the actual
/// styling the dashboard renders with.
///
/// Any layout assertion the card triggers in the app must reproduce here.
Widget dashboardContext(Widget child) {
  return MaterialApp(
    theme: AppTheme.light,
    home: Scaffold(
      body: Stack(
        children: [
          const Positioned.fill(child: ColoredBox(color: Color(0xFFE8EEF4))),
          Positioned(
            left: AppDesignTokens.space16,
            right: AppDesignTokens.space16,
            bottom: AppDesignTokens.space16,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: AppDesignTokens.maxCardWidth),
                child: Material(
                  type: MaterialType.card,
                  elevation: 6,
                  child: Container(
                    padding: const EdgeInsets.all(AppDesignTokens.space16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(height: AppDesignTokens.space16),
                        child,
                        const SizedBox(height: 56, child: Placeholder()),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

DriverOffer offerWith({int? eta, int? distance}) => DriverOffer(
      id: 'offer-1',
      requestId: 'req-1',
      expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 15)),
      etaSeconds: eta,
      distanceMeters: distance,
    );

void main() {
  group('offer card inside the real dashboard constraints', () {
    testWidgets('renders with ETA and distance without layout errors', (tester) async {
      await tester.pumpWidget(dashboardContext(
        PassengerOfferCard(
          offer: offerWith(eta: 120, distance: 650),
          onAccept: () async {},
          onDecline: () async {},
        ),
      ));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('passenger-offer-card')), findsOneWidget);
    });

    testWidgets('renders with no ETA and no distance (OSRM fallback) without layout errors', (tester) async {
      // Both metric rows absent -> the metrics Row has no children at all.
      await tester.pumpWidget(dashboardContext(
        PassengerOfferCard(
          offer: offerWith(eta: null, distance: null),
          onAccept: () async {},
          onDecline: () async {},
        ),
      ));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('passenger-offer-card')), findsOneWidget);
    });

    testWidgets('the accept button is hit-testable (a zero-size box is not tappable)', (tester) async {
      var accepted = 0;
      await tester.pumpWidget(dashboardContext(
        PassengerOfferCard(
          offer: offerWith(eta: 120, distance: 650),
          onAccept: () async => accepted++,
          onDecline: () async {},
        ),
      ));
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('offer-accept')));
      await tester.pump();

      expect(accepted, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('narrow phone width still lays out without overflow', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(dashboardContext(
        PassengerOfferCard(
          offer: offerWith(eta: 900, distance: 12500),
          onAccept: () async {},
          onDecline: () async {},
        ),
      ));
      await tester.pump();

      expect(tester.takeException(), isNull);
    });
  });

  group('offer card at every real-world width, with real dispatch values', () {
    // The exact figures from the live 3-client manual test: driver1 offered
    // this passenger at 276 s / 2176 m via osrm_table.
    const realEta = 276;
    const realDistance = 2176;

    for (final width in [320.0, 360.0, 400.0, 1024.0]) {
      testWidgets('width=${width.toInt()}px: no exceptions, both buttons visible and tappable', (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var accepted = 0;
        var declined = 0;
        await tester.pumpWidget(dashboardContext(
          PassengerOfferCard(
            offer: offerWith(eta: realEta, distance: realDistance),
            onAccept: () async => accepted++,
            onDecline: () async => declined++,
          ),
        ));
        await tester.pump();

        // No RenderFlex overflow, no infinite-width BoxConstraints, no
        // "Cannot hit test a render box with no size" -- any layout
        // assertion at all fails this immediately.
        expect(tester.takeException(), isNull);

        expect(find.byKey(const ValueKey('passenger-offer-card')), findsOneWidget);
        final acceptFinder = find.byKey(const ValueKey('offer-accept'));
        final declineFinder = find.byKey(const ValueKey('offer-decline'));
        expect(acceptFinder, findsOneWidget);
        expect(declineFinder, findsOneWidget);

        // A widget with a real, positive size -- not the zero-size box a
        // Size(double.infinity, ...) constraint failure produces.
        final acceptSize = tester.getSize(acceptFinder);
        final declineSize = tester.getSize(declineFinder);
        expect(acceptSize.width, greaterThan(0));
        expect(acceptSize.height, greaterThan(0));
        expect(acceptSize.width.isFinite, isTrue);
        expect(declineSize.width, greaterThan(0));
        expect(declineSize.height, greaterThan(0));
        expect(declineSize.width.isFinite, isTrue);

        await tester.tap(acceptFinder);
        await tester.tap(declineFinder);
        await tester.pump();

        expect(accepted, 1);
        expect(declined, 1);
        expect(tester.takeException(), isNull);
      });
    }
  });
}
