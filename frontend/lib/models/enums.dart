enum AppRole { passenger, driver }

extension AppRoleX on AppRole {
  String get value => name;

  static AppRole? fromValue(String? raw) {
    switch (raw) {
      case 'passenger':
        return AppRole.passenger;
      case 'driver':
        return AppRole.driver;
      default:
        return null;
    }
  }
}

enum DriverStatus { offline, available, almostFull, full }

extension DriverStatusX on DriverStatus {
  String get value {
    switch (this) {
      case DriverStatus.offline:
        return 'offline';
      case DriverStatus.available:
        return 'available';
      case DriverStatus.almostFull:
        return 'almost_full';
      case DriverStatus.full:
        return 'full';
    }
  }

  static DriverStatus fromValue(String? raw) {
    switch (raw) {
      case 'available':
        return DriverStatus.available;
      case 'almost_full':
        return DriverStatus.almostFull;
      case 'full':
        return DriverStatus.full;
      default:
        return DriverStatus.offline;
    }
  }

  static DriverStatus fromSeats(int seats) {
    if (seats <= 0) return DriverStatus.full;
    if (seats == 1) return DriverStatus.almostFull;
    return DriverStatus.available;
  }
}

/// A passenger's live presence state. There is no ACKNOWLEDGED/PICKED_UP
/// state any more -- presence only ever moves WAITING -> CANCELLED/EXPIRED.
enum RequestStatus { waiting, cancelled, expired }

extension RequestStatusX on RequestStatus {
  String get value {
    switch (this) {
      case RequestStatus.waiting:
        return 'waiting';
      case RequestStatus.cancelled:
        return 'cancelled';
      case RequestStatus.expired:
        return 'expired';
    }
  }

  static RequestStatus fromValue(String? raw) {
    switch (raw) {
      case 'cancelled':
        return RequestStatus.cancelled;
      case 'expired':
        return RequestStatus.expired;
      default:
        return RequestStatus.waiting;
    }
  }

  bool get isActive => this == RequestStatus.waiting;
}

enum Direction { aToB, bToA }

extension DirectionX on Direction {
  String get value {
    switch (this) {
      case Direction.aToB:
        return 'a_to_b';
      case Direction.bToA:
        return 'b_to_a';
    }
  }

  static Direction? fromValue(String? raw) {
    switch (raw) {
      case 'a_to_b':
        return Direction.aToB;
      case 'b_to_a':
        return Direction.bToA;
      default:
        return null;
    }
  }

  Direction get opposite =>
      this == Direction.aToB ? Direction.bToA : Direction.aToB;
}

enum ReportType {
  foundPassengers,
  didNotFindPassengers,
  serviceFull,
  serviceEnded,
}

extension ReportTypeX on ReportType {
  String get value {
    switch (this) {
      case ReportType.foundPassengers:
        return 'found_passengers';
      case ReportType.didNotFindPassengers:
        return 'did_not_find_passengers';
      case ReportType.serviceFull:
        return 'service_full';
      case ReportType.serviceEnded:
        return 'service_ended';
    }
  }

  static ReportType fromValue(String raw) {
    switch (raw) {
      case 'did_not_find_passengers':
        return ReportType.didNotFindPassengers;
      case 'service_full':
        return ReportType.serviceFull;
      case 'service_ended':
        return ReportType.serviceEnded;
      default:
        return ReportType.foundPassengers;
    }
  }
}
