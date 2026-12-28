import 'dart:async';

import '../../core/intercepted_request.dart';
import '../../core/intercepted_response.dart';
import '../../core/interceptor.dart';
import '../../core/message_inspection.dart';
import '../../core/request_semantics.dart';
import 'token_source.dart';

/// Authenticates requests, and refreshes the access token when it is rejected.
///
/// When several requests are rejected at the same time, the token is refreshed
/// once. Safe requests are repeated once with the new token. Applications can
/// opt other requests into replay with [shouldReplay].
///
/// A server can reject a token with a status code, or, in GraphQL, with an error
/// inside a response whose status code is 200. Both are recognized.
///
/// A request that already carries the header [headerName] is sent unchanged.
/// A request with a streamed body causes the token to be refreshed, but is not
/// repeated: its caller receives the rejection.
final class AuthInterceptor extends Interceptor {
  /// Creates an interceptor that authenticates requests to [hosts].
  ///
  /// The [tokenSource] supplies and refreshes the access tokens.
  ///
  /// The [hosts] are the only servers that receive the token, for example
  /// `{'api.example.com'}`. Subdomains have to be listed separately. This keeps
  /// the token from leaking when the same client fetches something from another
  /// server.
  ///
  /// The [headerName] is the header that carries the token.
  ///
  /// The [scheme] is written before the token, separated by a space. Pass an
  /// empty string to send the token on its own.
  ///
  /// The [unauthenticatedStatusCodes] are the status codes that mean that the
  /// token was rejected. Do not include `403` unless the server uses it for
  /// expired tokens, because every such response causes a refresh.
  ///
  /// The [unauthenticatedErrorCodes] are the values of `extensions.code` with
  /// which a GraphQL server reports the same. The default is the code used by
  /// Apollo Server. Hasura, for example, uses `invalid-jwt`.
  ///
  /// If [shouldAuthenticate] returns `false` for a request, it is sent without
  /// a token. Use it to leave out public endpoints, such as the one for signing
  /// in. By default, every request to [hosts] is authenticated.
  ///
  /// The [onSessionExpired] callback is called when [TokenSource.refresh]
  /// returns `null`, once for each such refresh. Use it to show the sign-in
  /// screen.
  ///
  /// The [onRefreshError] callback receives any error thrown by
  /// [TokenSource.refresh]. The affected requests complete with the original
  /// rejection.
  AuthInterceptor({
    required this.tokenSource,
    required Set<String> hosts,
    this.headerName = 'Authorization',
    this.scheme = 'Bearer',
    this.unauthenticatedStatusCodes = const {401},
    this.unauthenticatedErrorCodes = const {'UNAUTHENTICATED'},
    this.shouldAuthenticate,
    this.shouldReplay,
    this.onSessionExpired,
    this.onRefreshError,
  }) : hosts = {for (final host in hosts) host.toLowerCase()};

  /// The source of the access tokens.
  final TokenSource tokenSource;

  /// The servers that receive the token, in lower case.
  final Set<String> hosts;

  /// The header that carries the token.
  final String headerName;

  /// The text written before the token, such as `Bearer`.
  final String scheme;

  /// The status codes that mean that the token was rejected.
  final Set<int> unauthenticatedStatusCodes;

  /// The codes of GraphQL errors that mean that the token was rejected.
  final Set<String> unauthenticatedErrorCodes;

  /// Decides whether a request to one of the [hosts] is authenticated.
  final bool Function(InterceptedRequest request)? shouldAuthenticate;

  /// Allows replay after rejection. By default only safe requests are replayed.
  /// Enable it for a write only if the API guarantees safe replay.
  final bool Function(InterceptedRequest request)? shouldReplay;

  /// Called when the session has ended and the user has to sign in again.
  final void Function()? onSessionExpired;

  /// Called when refreshing the token fails with an error.
  final void Function(Object error, StackTrace stackTrace)? onRefreshError;

  /// The refresh in progress, which concurrent requests share.
  Future<String?>? _refreshing;

  @override
  InterceptorStage get stage => InterceptorStage.authentication;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) async {
    if (!hosts.contains(request.url.host) ||
        request.header(headerName) != null ||
        !(shouldAuthenticate?.call(request) ?? true)) {
      return next(request);
    }
    final token = await request.orAborted(tokenSource.read());
    if (token == null || token.isEmpty) return next(request);

    final response = await next(_authenticate(request, token));
    final isRejected = isUnauthenticated(
      request,
      response,
      statusCodes: unauthenticatedStatusCodes,
      errorCodes: unauthenticatedErrorCodes,
    );
    if (!isRejected) return response;

    // This request was sent by TokenSource.refresh itself. Waiting for the
    // refresh to complete would make it wait for itself forever.
    if (Zone.current[this] == true) return response;

    final String? newToken;
    try {
      newToken = await request.orAborted(_replaceToken(token));
      if (newToken == null ||
          !request.isReplayable ||
          !(shouldReplay?.call(request) ??
              request.semantics == RequestSemantics.safe)) {
        return response;
      }
    } catch (_) {
      response.discard();
      rethrow;
    }
    response.discard();
    return next(_authenticate(request, newToken));
  }

  InterceptedRequest _authenticate(InterceptedRequest request, String token) =>
      request.withHeader(headerName, scheme.isEmpty ? token : '$scheme $token');

  Future<String?> _replaceToken(String rejectedToken) => _refreshing ??=
      _readOrRefresh(rejectedToken).whenComplete(() => _refreshing = null);

  Future<String?> _readOrRefresh(String rejectedToken) async {
    final String? token;
    try {
      // Another request may have replaced the token since this one was sent.
      final current = await tokenSource.read();
      if (current != null && current.isNotEmpty && current != rejectedToken) {
        return current;
      }
      token = await runZoned(
        () => tokenSource.refresh(rejectedToken),
        zoneValues: {this: true},
      );
    } catch (error, stackTrace) {
      onRefreshError?.call(error, stackTrace);
      return null;
    }
    if (token == null || token.isEmpty) {
      onSessionExpired?.call();
      return null;
    }
    return token;
  }
}
