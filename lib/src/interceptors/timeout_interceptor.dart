import 'dart:async';

import '../core/intercepted_request.dart';
import '../core/intercepted_response.dart';
import '../core/interceptor.dart';

/// Cancels requests that take too long, and fails them with a
/// [TimeoutException].
///
/// The limit applies to each attempt of a `RetryInterceptor` and includes
/// time spent buffering the body. When a response is returned as a stream, the
/// limit ends when the stream is handed to the caller.
final class TimeoutInterceptor extends Interceptor {
  /// Creates an interceptor that limits requests to [timeout].
  ///
  /// The [timeoutFor] function chooses a different limit for individual
  /// requests, such as large uploads. The default applies if it returns `null`.
  const TimeoutInterceptor({
    this.timeout = const Duration(seconds: 30),
    this.timeoutFor,
  });

  /// The limit for requests for which [timeoutFor] does not choose another.
  final Duration timeout;

  /// Chooses the limit for a request.
  final RequestResolver<Duration>? timeoutFor;

  @override
  InterceptorStage get stage => InterceptorStage.timeout;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) {
    final limit = timeoutFor?.call(request) ?? timeout;
    // Completes when either the caller or this interceptor cancels the request.
    final abort = Completer<void>();
    void cancel() {
      if (!abort.isCompleted) abort.complete();
    }

    request.abortTrigger?.then((_) => cancel());
    final response = next(request.copyWith(abortTrigger: abort.future));
    return response.timeout(
      limit,
      onTimeout: () {
        cancel();
        // Not every client can cancel a request. Release a late response.
        response.then((late) => late.discard()).ignore();
        throw TimeoutException('No response from ${request.url.host}', limit);
      },
    );
  }
}
