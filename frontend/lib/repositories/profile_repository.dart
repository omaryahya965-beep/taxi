import '../models/enums.dart';
import '../models/profile.dart';

abstract class ProfileRepository {
  Future<Profile?> getById(String id);
  Future<Profile> setRole({required String id, required AppRole role});
}
