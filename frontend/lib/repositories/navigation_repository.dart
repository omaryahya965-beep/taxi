import '../models/pickup_route.dart';

abstract class NavigationRepository {
  /// Road route from the acknowledging driver to the passenger of [requestId].
  /// Works for the acknowledging driver and for the owning passenger.
  Future<PickupRoute> pickupRoute(String requestId);
}
