import '../core/interceptor.dart';
import '../interceptors/buffering_interceptor.dart';

/// Interceptors in the order in which they process a request.
///
/// Dio and GraphQL links share this, so that interceptors behave alike in both.
final class InterceptorChain {
  /// Creates a chain that sorts [interceptors] by their stage.
  ///
  /// Adds a [BufferingInterceptor] if there is none, since others rely on it to
  /// notice failures that happen while the body is being received.
  InterceptorChain(List<Interceptor> interceptors)
      : interceptors = List.unmodifiable([
          for (final stage in InterceptorStage.values) ...[
            ...interceptors.where((interceptor) => interceptor.stage == stage),
            if (stage == InterceptorStage.body &&
                !interceptors.any((i) => i is BufferingInterceptor))
              const BufferingInterceptor(),
          ],
        ]);

  /// The interceptors, from the first to the last to see a request.
  final List<Interceptor> interceptors;

  /// Returns a handler that passes requests through the chain, and then to
  /// [transport].
  RequestHandler bind(RequestHandler transport) => interceptors.reversed.fold(
        transport,
        (next, interceptor) =>
            (request) => interceptor.intercept(request, next),
      );
}
