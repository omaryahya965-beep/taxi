import '../../models/enums.dart';
import '../../models/profile.dart';
import '../constants/app_strings.dart';
import 'validators.dart';

class NearbyItem<T> {
  const NearbyItem({required this.item, required this.distanceMeters});

  final T item;
  final double distanceMeters;
}

class NearbyFilter {
  NearbyFilter._();

  static List<NearbyItem<Driver>> activeDrivers({
    required List<Driver> drivers,
    required double fromLat,
    required double fromLng,
    String? serviceId,
    double radiusMeters = MapConstants.nearbyDriverRadiusMeters,
    DateTime? now,
  }) {
    final items = <NearbyItem<Driver>>[];
    for (final d in drivers) {
      if (serviceId != null && d.serviceId != serviceId) continue;
      if (d.status == DriverStatus.offline) continue;
      if (!d.isActiveNow(now: now)) continue;
      if (!Validators.isValidLatLng(d.latitude, d.longitude)) continue;
      final meters = GeoUtils.distanceMeters(
        fromLat: fromLat,
        fromLng: fromLng,
        toLat: d.latitude!,
        toLng: d.longitude!,
      );
      if (meters <= radiusMeters) {
        items.add(NearbyItem(item: d, distanceMeters: meters));
      }
    }
    items.sort((a, b) => a.distanceMeters.compareTo(b.distanceMeters));
    return items;
  }

  static List<NearbyItem<PassengerRequest>> waitingPassengers({
    required List<PassengerRequest> requests,
    required double fromLat,
    required double fromLng,
    String? serviceId,
    double radiusMeters = MapConstants.nearbyPassengerRadiusMeters,
    DateTime? now,
  }) {
    final items = <NearbyItem<PassengerRequest>>[];
    for (final r in requests) {
      if (serviceId != null && r.serviceId != serviceId) continue;
      if (!r.isFresh(now: now)) continue;
      if (!Validators.isValidLatLng(r.latitude, r.longitude)) continue;
      final meters = GeoUtils.distanceMeters(
        fromLat: fromLat,
        fromLng: fromLng,
        toLat: r.latitude!,
        toLng: r.longitude!,
      );
      if (meters <= radiusMeters) {
        items.add(NearbyItem(item: r, distanceMeters: meters));
      }
    }
    items.sort((a, b) => a.distanceMeters.compareTo(b.distanceMeters));
    return items;
  }
}
