class AppUser {
  const AppUser({
    required this.id,
    this.email = '',
    this.isAnonymous = false,
  });

  final String id;
  final String email;
  final bool isAnonymous;
}
