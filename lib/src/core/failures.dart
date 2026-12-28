import 'dart:async';

import 'package:http/http.dart' as http;

/// Thrown when a request is rejected without being sent, because the server it
/// is addressed to has been failing.
///
/// The request never left the device, so sending it again later cannot
/// duplicate its effects.
final class CircuitOpenException extends http.ClientException {
  /// Creates an exception for a request to [uri].
  ///
  /// The [retryAfter] is how long to wait before the server is tried again.
  CircuitOpenException(Uri uri, {required this.retryAfter})
      : super('Circuit breaker is open for ${uri.host}', uri);

  /// How long to wait before the server is tried again.
  ///
  /// This is [Duration.zero] when a request is already testing whether the
  /// server has recovered.
  final Duration retryAfter;
}

/// Whether [error] means that the server could not be reached, or did not
/// answer in time.
///
/// Returns `false` for a request that its caller cancelled, and for a
/// [CircuitOpenException], because repeating either immediately is pointless.
bool isTransientFailure(Object error) => switch (error) {
      http.RequestAbortedException() || CircuitOpenException() => false,
      http.ClientException() || TimeoutException() => true,
      _ => false,
    };
