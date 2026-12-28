import 'dart:math';

import 'package:clock/clock.dart';
import 'package:http_parser/http_parser.dart';

import '../../core/failures.dart';
import '../../core/intercepted_response.dart';
import '../../core/request_semantics.dart';

/// Decides whether a request is attempted again, and how long to wait first.
///
/// By default, the wait is random, up to a limit that doubles with every
/// attempt. The randomness keeps many clients from retrying in step after an
/// outage.
final class RetryPolicy {
  /// Creates a policy that makes up to [maxAttempts] attempts.
  ///
  /// The [maxAttempts] includes the first attempt, so 1 disables retries.
  ///
  /// The [baseDelay] is the limit of the wait after the first attempt. It
  /// doubles after each further attempt, up to [maxDelay].
  ///
  /// The [maxDelay] is the longest time to wait. If the server asks for a
  /// longer wait with a `Retry-After` header, the request is not retried.
  ///
  /// If [useJitter] is `false`, the wait is not random, and always as long as
  /// the limit.
  ///
  /// The [backoff] function replaces the calculation of the limit. It receives
  /// the number of attempts made so far, starting at 1. Its result is subject
  /// to [maxDelay] and [useJitter].
  ///
  /// The [retryStatusCodes] are the status codes that are retried.
  ///
  /// The [retryableSemantics] are the kinds of requests that are retried. Add
  /// [RequestSemantics.idempotent] to retry `PUT` and `DELETE` requests as
  /// well. Adding [RequestSemantics.unsafe] can duplicate orders, payments, and
  /// the like, because a request may have been executed even if no response
  /// arrived.
  ///
  /// The [isRetryableError] function decides which errors are retried. By
  /// default, failed connections and timeouts are.
  ///
  /// If [respectRetryAfter] is `false`, the `Retry-After` header is ignored.
  const RetryPolicy({
    this.maxAttempts = 3,
    this.baseDelay = const Duration(milliseconds: 300),
    this.maxDelay = const Duration(seconds: 30),
    this.useJitter = true,
    this.backoff,
    this.retryStatusCodes = const {408, 429, 500, 502, 503, 504},
    this.retryableSemantics = const {RequestSemantics.safe},
    this.isRetryableError = isTransientFailure,
    this.respectRetryAfter = true,
  }) : assert(maxAttempts > 0, 'maxAttempts must be positive');

  /// Creates a policy that never retries.
  const RetryPolicy.never() : this(maxAttempts: 1);

  // One generator is shared, since generators created at the same time could
  // produce the same numbers.
  static final Random _random = Random();

  /// The largest number of attempts, including the first.
  final int maxAttempts;

  /// The limit of the wait after the first attempt.
  final Duration baseDelay;

  /// The longest time to wait between attempts.
  final Duration maxDelay;

  /// Whether the wait is random.
  final bool useJitter;

  /// Calculates the limit of the wait from the number of attempts made so far.
  final Duration Function(int attempt)? backoff;

  /// The status codes that are retried.
  final Set<int> retryStatusCodes;

  /// The kinds of requests that are retried.
  final Set<RequestSemantics> retryableSemantics;

  /// Decides which errors are retried.
  final bool Function(Object error) isRetryableError;

  /// Whether the `Retry-After` header is obeyed.
  final bool respectRetryAfter;

  /// Returns how long to wait before retrying after [response], or `null` if
  /// the response is final.
  ///
  /// The [attempt] is the number of attempts made so far, starting at 1.
  Duration? delayAfterResponse(InterceptedResponse response, int attempt) {
    if (attempt >= maxAttempts ||
        !retryStatusCodes.contains(response.statusCode)) {
      return null;
    }
    final requested = respectRetryAfter
        ? _parseRetryAfter(response.headers['retry-after'])
        : null;
    if (requested == null) return _delay(attempt);
    return requested > maxDelay ? null : requested;
  }

  /// Returns how long to wait before retrying after [error], or `null` if the
  /// error is final.
  ///
  /// The [attempt] is the number of attempts made so far, starting at 1.
  Duration? delayAfterError(Object error, int attempt) =>
      attempt < maxAttempts && isRetryableError(error) ? _delay(attempt) : null;

  Duration _delay(int attempt) {
    // The exponent is limited to keep the product from overflowing.
    var limit =
        backoff?.call(attempt) ?? baseDelay * (1 << min(attempt - 1, 20));
    if (limit > maxDelay) limit = maxDelay;
    if (limit.isNegative) limit = Duration.zero;
    return useJitter ? limit * _random.nextDouble() : limit;
  }

  /// Parses a header that contains either a number of seconds or a date.
  static Duration? _parseRetryAfter(String? header) {
    if (header == null) return null;
    final seconds = int.tryParse(header.trim());
    if (seconds != null) return seconds < 0 ? null : Duration(seconds: seconds);
    try {
      final delay = parseHttpDate(header.trim()).difference(clock.now());
      return delay.isNegative ? Duration.zero : delay;
    } on FormatException {
      return null;
    }
  }
}
