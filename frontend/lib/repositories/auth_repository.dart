import '../models/enums.dart';
import '../models/profile.dart';

abstract class AuthRepository {
  Stream<AppUser?> authStateChanges();
  AppUser? get currentUser;
  Future<void> signIn({required String email, required String password});
  Future<void> signUp({
    required String email,
    required String password,
    required String fullName,
    required AppRole role,
    String? phone,
  });
  Future<void> resetPassword(String email);
  Future<void> signOut();
  /// Creates or restores the invisible passenger guest session.
  Future<void> signInAnonymously();
  bool get isAnonymousSession;
}
