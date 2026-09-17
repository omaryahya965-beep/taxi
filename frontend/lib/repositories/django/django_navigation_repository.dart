import '../../models/pickup_route.dart';
import '../navigation_repository.dart';
import 'django_backend.dart';

class DjangoNavigationRepository implements NavigationRepository {
  DjangoNavigationRepository(this.backend);

  final DjangoBackend backend;

  @override
  Future<PickupRoute> pickupRoute(String requestId) async {
    final json = await backend.navigation.pickupRoute(requestId, auth: backend.activeAuth);
    return PickupRoute.fromJson(json);
  }
}
