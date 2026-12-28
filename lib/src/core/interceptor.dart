import 'intercepted_request.dart';
import 'intercepted_response.dart';

/// Sends a request to the rest of the chain and returns its response.
typedef RequestHandler = Future<InterceptedResponse> Function(
  InterceptedRequest request,
);

/// Chooses a value for a single request.
///
/// Returning `null` selects the default configured on the interceptor.
typedef RequestResolver<T extends Object> = T? Function(
  InterceptedRequest request,
);

/// The position of an [Interceptor] in the chain, from the caller to the network.
///
/// Interceptors are sorted by stage, so they can be added in any order. Those
/// in the same stage keep the order in which they were added.
enum InterceptorStage {
  /// Sees each request once, before anything else happens.
  application,

  /// Adds credentials, so that the following stages can tell users apart.
  authentication,

  /// Answers from a cache, which skips the following stages.
  cache,

  /// Shares a response between identical requests.
  deduplication,

  /// Rejects requests to a server that keeps failing.
  circuitBreaker,

  /// Repeats the following stages after a failure.
  retry,

  /// Limits the time of a single attempt.
  timeout,

  /// Sees every attempt, just as it is sent.
  attempt,

  /// Receives the response body, on behalf of the previous stages.
  body,
}

/// A step in the processing of an HTTP request.
///
/// An interceptor wraps the rest of the chain, which it receives as a
/// [RequestHandler]. It can change the request before calling the handler,
/// change the response afterwards, call the handler several times, or not call
/// it at all.
///
/// The following interceptor adds a header to every request:
///
/// ```dart
/// final class LocaleInterceptor extends Interceptor {
///   const LocaleInterceptor(this.locale);
///
///   final String locale;
///
///   @override
///   Future<InterceptedResponse> intercept(
///     InterceptedRequest request,
///     RequestHandler next,
///   ) =>
///       next(request.withHeader('Accept-Language', locale));
/// }
/// ```
///
/// Implementations must follow these rules:
///
///  * Handle concurrent calls, since one instance serves every request.
///  * Call `next` more than once only if [InterceptedRequest.isReplayable] is
///    `true`.
///  * Call [InterceptedResponse.discard] on a response that is not returned.
abstract class Interceptor {
  /// Creates an interceptor.
  const Interceptor();

  /// The position of this interceptor in the chain.
  ///
  /// This is [InterceptorStage.application] unless overridden.
  InterceptorStage get stage => InterceptorStage.application;

  /// Processes [request], calling [next] to continue down the chain.
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  );
}
