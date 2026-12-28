import 'dart:async';

import 'package:http/http.dart' as http;

import '../core/intercepted_request.dart';
import '../core/intercepted_response.dart';
import '../core/interceptor.dart';
import '../core/request_key.dart';
import '../core/request_semantics.dart';

/// Sends identical concurrent requests only once, and shares the response.
///
/// This helps when several widgets ask for the same data at the same time.
/// Only requests that are [RequestSemantics.safe] are shared, which includes
/// GraphQL queries.
///
/// Callers stay independent: cancelling one request does not cancel the others,
/// even if it is the one that was sent. If the shared request fails, however,
/// it fails for every caller.
///
/// Responses are buffered so that they can be shared. For event streams and
/// responses larger than [maxSharedBytes], each caller sends its own request. The same goes for requests that are
/// [InterceptedRequest.prefersStreaming].
final class DeduplicationInterceptor extends Interceptor {
  /// Creates an interceptor that shares identical concurrent requests.
  ///
  /// The [keyBuilder] decides which requests are identical. A custom one must
  /// take the credentials and the body of the request into account.
  ///
  /// The [maxSharedBytes] is the largest body to share, even when its size is
  /// unknown before it arrives.
  ///
  /// If [shouldDeduplicate] returns `false` for a request, it is always sent.
  /// Use it to leave out endpoints that stream data without a recognizable
  /// content type.
  DeduplicationInterceptor({
    this.keyBuilder = defaultRequestKey,
    this.scopeFor,
    this.maxSharedBytes = 10 * 1024 * 1024,
    this.shouldDeduplicate,
  });

  /// Decides which requests are identical.
  final RequestKeyBuilder keyBuilder;

  /// Partitions in-flight requests by session or tenant when credentials are
  /// hidden. Returning null or an empty string sends the request independently.
  final RequestScopeResolver? scopeFor;

  /// The size of the largest body to share, in bytes.
  final int maxSharedBytes;

  /// Decides whether a request can be shared.
  final bool Function(InterceptedRequest request)? shouldDeduplicate;

  final Map<String, Completer<_Outcome>> _inFlight = {};

  @override
  InterceptorStage get stage => InterceptorStage.deduplication;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) async {
    if (request.semantics != RequestSemantics.safe ||
        !request.isReplayable ||
        request.prefersStreaming ||
        !(shouldDeduplicate?.call(request) ?? true)) {
      return next(request);
    }
    final scope = scopeFor?.call(request);
    if (scopeFor != null && (scope == null || scope.isEmpty)) {
      return next(request);
    }
    final baseKey = keyBuilder(request);
    final key = scope == null ? baseKey : scopedRequestKey(baseKey, scope);
    while (true) {
      final leader = _inFlight[key];
      if (leader == null) return _lead(key, request, next);
      switch (await request.orAborted(leader.future)) {
        case _Shared(:final response):
          return response;
        case _Failed(:final error, :final stackTrace):
          Error.throwWithStackTrace(error, stackTrace);
        case _NotShareable():
          return next(request);
        case _Cancelled():
        // Try again: the first of the remaining callers sends the request.
      }
    }
  }

  Future<InterceptedResponse> _lead(
    String key,
    InterceptedRequest request,
    RequestHandler next,
  ) async {
    final completer = _inFlight[key] = Completer<_Outcome>();
    void complete(_Outcome outcome) {
      _inFlight.remove(key);
      completer.complete(outcome);
    }

    try {
      var response = await next(request);
      if (!response.isEventStream) {
        response = await response.bufferUpTo(maxSharedBytes);
      }
      final bytes = response.bodyBytes;
      complete(
        bytes != null &&
                !response.isEventStream &&
                bytes.length <= maxSharedBytes
            ? _Shared(response)
            : const _NotShareable(),
      );
      return response;
    } on http.RequestAbortedException {
      complete(const _Cancelled());
      rethrow;
    } catch (error, stackTrace) {
      complete(_Failed(error, stackTrace));
      rethrow;
    }
  }
}

/// How a shared request ended.
sealed class _Outcome {
  const _Outcome();
}

final class _Shared extends _Outcome {
  const _Shared(this.response);
  final InterceptedResponse response;
}

final class _Failed extends _Outcome {
  const _Failed(this.error, this.stackTrace);
  final Object error;
  final StackTrace stackTrace;
}

final class _NotShareable extends _Outcome {
  const _NotShareable();
}

final class _Cancelled extends _Outcome {
  const _Cancelled();
}
