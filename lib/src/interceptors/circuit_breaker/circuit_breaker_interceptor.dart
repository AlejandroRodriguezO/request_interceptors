import '../../core/failures.dart';
import '../../core/intercepted_request.dart';
import '../../core/intercepted_response.dart';
import '../../core/interceptor.dart';
import 'circuit_breaker.dart';

/// Rejects requests to a server that keeps failing, until it recovers.
///
/// This spares users from waiting for a timeout every time, and gives an
/// overloaded server time to recover. Rejected requests fail immediately with a
/// [CircuitOpenException].
///
/// Servers are told apart by host and port. A request counts as failed if the
/// server is unreachable, does not answer in time, or answers with a status
/// code accepted by [isFailureStatus]. A cancelled request counts neither as a
/// failure nor as a success.
///
/// Combine this with a `TimeoutInterceptor`. Otherwise, a request that never
/// completes can keep the interceptor from noticing that a server recovered.
final class CircuitBreakerInterceptor extends Interceptor {
  /// Creates an interceptor with a separate circuit breaker for each server.
  ///
  /// The [failureThreshold] is the number of consecutive failures after which
  /// requests are rejected. A request counts once, however many times a
  /// `RetryInterceptor` attempts it.
  ///
  /// The [cooldown] is how long requests are rejected before one is sent to
  /// test whether the server has recovered.
  ///
  /// The [isFailureStatus] function decides whether a status code means that
  /// the server is in trouble. By default, codes from 500 are.
  ///
  /// The [onStateChanged] callback receives the server, in the form
  /// `host:port`, and its new state.
  CircuitBreakerInterceptor({
    this.failureThreshold = 5,
    this.cooldown = const Duration(seconds: 30),
    this.isFailureStatus = _isServerError,
    this.onStateChanged,
  })  : assert(failureThreshold > 0, 'failureThreshold must be positive'),
        assert(cooldown > Duration.zero, 'cooldown must be positive');

  static bool _isServerError(int statusCode) => statusCode >= 500;

  /// The number of consecutive failures after which requests are rejected.
  final int failureThreshold;

  /// How long requests are rejected before one is sent as a test.
  final Duration cooldown;

  /// Decides whether a status code means that the server is in trouble.
  final bool Function(int statusCode) isFailureStatus;

  /// Called with a server and its new state.
  final void Function(String server, CircuitState state)? onStateChanged;

  final Map<String, CircuitBreaker> _breakers = {};

  /// Returns the state of the server that [url] belongs to.
  CircuitState stateOf(Uri url) =>
      _breakers[_serverOf(url)]?.state ?? CircuitState.closed;

  @override
  InterceptorStage get stage => InterceptorStage.circuitBreaker;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) async {
    final server = _serverOf(request.url);
    final breaker = _breakers[server] ??= CircuitBreaker(
      failureThreshold: failureThreshold,
      cooldown: cooldown,
      onStateChanged: (state) => onStateChanged?.call(server, state),
    );
    final permit = breaker.tryAcquire();
    if (permit == null) {
      throw CircuitOpenException(
        request.url,
        retryAfter: breaker.remainingCooldown,
      );
    }

    final InterceptedResponse response;
    try {
      response = await next(request);
    } catch (error) {
      isTransientFailure(error) ? permit.fail() : permit.release();
      rethrow;
    }
    isFailureStatus(response.statusCode) ? permit.fail() : permit.succeed();
    return response;
  }

  static String _serverOf(Uri url) => '${url.host}:${url.port}';
}
