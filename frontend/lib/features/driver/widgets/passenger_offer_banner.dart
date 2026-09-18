/// What the driver's passenger sheet should say about dispatch state for one
/// waiting passenger, before any accept/decline action is possible.
///
/// Kept as a small pure function so the exact bug this guards against --
/// claiming a passenger is "offered to another driver" whenever it merely
/// isn't offered to *this* driver, even when no one holds any offer at all --
/// is a unit-testable decision, not something only visible by reading a
/// widget's nested `if`s.
enum PassengerOfferBanner {
  /// The request is already acknowledged: no banner, no accept button here.
  none,

  /// This driver holds the live offer: show the accept/decline actions.
  offeredToMe,

  /// The server confirms some other driver currently holds a live offer.
  offeredElsewhere,

  /// Nobody holds an offer for this passenger yet (dispatch has not reached
  /// them, or no eligible driver exists right now).
  searching,

  /// This driver once held (and lost, via timeout or decline) an offer for
  /// this passenger, and may manually claim it via the same "أنا جاي"
  /// action, even though the automatic offer now sits with someone else (or
  /// with nobody). See docs/DISPATCH.md "Manual claim".
  canManualClaim,
}

PassengerOfferBanner resolvePassengerOfferBanner({
  required bool isAcknowledged,
  required bool isOfferedToMe,
  required bool hasPendingOffer,
  bool previouslyOfferedToMe = false,
}) {
  if (isAcknowledged) return PassengerOfferBanner.none;
  if (isOfferedToMe) return PassengerOfferBanner.offeredToMe;
  if (previouslyOfferedToMe) return PassengerOfferBanner.canManualClaim;
  if (hasPendingOffer) return PassengerOfferBanner.offeredElsewhere;
  return PassengerOfferBanner.searching;
}
