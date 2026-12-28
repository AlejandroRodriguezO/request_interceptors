import '../../core/intercepted_request.dart';
import '../../core/intercepted_response.dart';
import '../../core/interceptor.dart';
import '../../core/request_semantics.dart';
import 'retry_policy.dart';

/// Describes a retry that is about to happen.
///
/// The `request` is the one that failed, and `attempt` the number of attempts
/// made so far. The `delay` is the time until the next attempt. Exactly one of
/// `error` and `statusCode` is set, and tells why the attempt failed.
typedef RetryEvent = ({
  InterceptedRequest request,
  int attempt,
  Duration delay,
  Object? error,
  int? statusCode,
});

/// Repeats requests that fail for reasons that are likely to be temporary.
///
/// By default, only requests that are [RequestSemantics.safe] are repeated.
/// That includes GraphQL queries, but not mutations. Requests
/// with a streamed body are never repeated.
///
/// If the last attempt fails too, its response or error is passed on.
/// Cancelling a request also ends the wait between two attempts.
///
/// A connection that fails while the body is being received is retried too,
/// except for event streams and downloads.
final class RetryInterceptor extends Interceptor {
  /// Creates an interceptor that repeats failed requests.
  ///
  /// The [policy] applies to every request, unless [policyFor] returns another
  /// one. Return [RetryPolicy.never] to exempt a request.
  ///
  /// The [onRetry] callback is called before each wait.
  const RetryInterceptor({
    this.policy = const RetryPolicy(),
    this.policyFor,
    this.onRetry,
  });

  /// The policy for requests for which [policyFor] does not choose another.
  final RetryPolicy policy;

  /// Chooses the policy for a request.
  final RequestResolver<RetryPolicy>? policyFor;

  /// Called before waiting for the next attempt.
  final void Function(RetryEvent event)? onRetry;

  @override
  InterceptorStage get stage => InterceptorStage.retry;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) async {
    final policy = policyFor?.call(request) ?? this.policy;
    if (!request.isReplayable ||
        !policy.retryableSemantics.contains(request.semantics)) {
      return next(request);
    }
    for (var attempt = 1;; attempt++) {
      Duration? delay;
      Object? failure;
      int? statusCode;
      try {
        final response = await next(request);
        delay = policy.delayAfterResponse(response, attempt);
        if (delay == null) return response;
        statusCode = response.statusCode;
        response.discard();
      } on Exception catch (error) {
        delay = policy.delayAfterError(error, attempt);
        if (delay == null) rethrow;
        failure = error;
      }
      onRetry?.call((
        request: request,
        attempt: attempt,
        delay: delay,
        error: failure,
        statusCode: statusCode,
      ));
      await request.orAborted(Future<void>.delayed(delay));
    }
  }
}
