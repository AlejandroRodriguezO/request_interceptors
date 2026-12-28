import '../core/intercepted_request.dart';
import '../core/intercepted_response.dart';
import '../core/interceptor.dart';

/// Waits for the complete body before passing a response on.
///
/// An [InterceptedResponse] normally arrives as soon as its headers do, while
/// the body is still on its way. This interceptor comes last in the chain, and
/// makes a failure during the body look like any other failure, so that
/// interceptors before it can retry it, limit its time, and log the body.
///
/// It is always active, so add it only to change its settings.
///
/// Event streams and responses known to be larger than [maxBytes] are passed on
/// without waiting. So are responses to requests that are
/// [InterceptedRequest.prefersStreaming], such as downloads with Dio.
final class BufferingInterceptor extends Interceptor {
  /// Creates an interceptor that buffers responses.
  ///
  /// The [maxBytes] limits buffering even when the body size is unknown.
  ///
  /// If [shouldBuffer] returns `false` for a request, its response is passed on
  /// without waiting. Use it for downloads whose progress is displayed, and for
  /// endpoints that stream data without a recognizable content type.
  const BufferingInterceptor({
    this.maxBytes = 10 * 1024 * 1024,
    this.shouldBuffer,
  });

  /// The size of the largest body to buffer, in bytes.
  final int maxBytes;

  /// Decides whether the response to a request is buffered.
  final bool Function(InterceptedRequest request)? shouldBuffer;

  @override
  InterceptorStage get stage => InterceptorStage.body;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) async {
    final response = await next(request);
    if (request.prefersStreaming ||
        response.isEventStream ||
        (response.contentLength ?? 0) > maxBytes ||
        !(shouldBuffer?.call(request) ?? true)) {
      return response;
    }
    return response.bufferUpTo(maxBytes);
  }
}
