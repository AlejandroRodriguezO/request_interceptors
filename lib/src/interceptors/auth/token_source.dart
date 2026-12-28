/// Supplies the access tokens that authenticate requests.
///
/// Implement this to connect the client to wherever an application keeps its
/// tokens, such as secure storage:
///
/// ```dart
/// final class SecureTokenSource implements TokenSource {
///   SecureTokenSource(this._storage, this._authApi);
///
///   final SecureStorage _storage;
///   final AuthApi _authApi;
///
///   @override
///   Future<String?> read() => _storage.read('access_token');
///
///   @override
///   Future<String?> refresh(String rejectedToken) async {
///     final refreshToken = await _storage.read('refresh_token');
///     if (refreshToken == null) return null;
///     final tokens = await _authApi.refresh(refreshToken);
///     await _storage.write('access_token', tokens.access);
///     await _storage.write('refresh_token', tokens.refresh);
///     return tokens.access;
///   }
/// }
/// ```
abstract interface class TokenSource {
  /// Returns the current access token, or `null` if nobody is signed in.
  ///
  /// This is called for every authenticated request, so it should be fast.
  Future<String?> read();

  /// Obtains, stores, and returns a new access token.
  ///
  /// The [rejectedToken] is the token that the server no longer accepts.
  ///
  /// The new token must be stored before the returned future completes, so that
  /// [read] returns it from then on.
  ///
  /// Return `null` if the session has ended and the user has to sign in again.
  /// Throw an exception if refreshing failed for a temporary reason, such as a
  /// lost connection: the session is then kept.
  ///
  /// This is never called again while a previous call is in progress.
  Future<String?> refresh(String rejectedToken);
}
