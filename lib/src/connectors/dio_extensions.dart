import 'package:dio/dio.dart' hide Interceptor;

import '../core/interceptor.dart';
import '../interceptors/cache/cache_interceptor.dart';
import '../interceptors/cache/cache_policy.dart';
import 'dio_adapter.dart';

/// Connects interceptors to an existing [Dio] client.
extension DioInterceptorExtension on Dio {
  /// Adds [interceptor] to this client.
  ///
  /// ```dart
  /// dio.addInterceptor(const RetryInterceptor());
  /// ```
  ///
  /// See [addInterceptors] for details.
  void addInterceptor(Interceptor interceptor) =>
      addInterceptors([interceptor]);

  /// Adds [interceptors] to this client, in addition to those added before.
  ///
  /// ```dart
  /// dio.addInterceptors([
  ///   AuthInterceptor(tokenSource: tokens, hosts: {'api.example.com'}),
  ///   CacheInterceptor(store: HiveCacheStore()),
  ///   const RetryInterceptor(),
  /// ]);
  /// ```
  ///
  /// Their order does not matter, because they are sorted by
  /// [Interceptor.stage].
  ///
  /// The [maxBufferedBodyBytes] is the size of the largest [FormData] to hold
  /// in memory. Larger ones are streamed, and cannot be repeated after a
  /// failure or an expired token. The default is 5 MiB.
  ///
  /// If it is `null`, the value from an earlier call is kept.
  ///
  /// ## Relation to Dio
  ///
  /// The interceptors in [Dio.interceptors] keep working. They run once for
  /// each request, before the ones added here.
  ///
  /// This wraps the [Dio.httpClientAdapter], and keeps its configuration, such
  /// as certificates and proxies. If you replace the adapter, do so before
  /// calling this, or the interceptors are lost.
  ///
  /// ## Errors
  ///
  /// Errors reach the caller as [DioException]s of the usual types:
  ///
  ///  * Errors of Dio itself are passed on unchanged.
  ///  * A timeout of a `TimeoutInterceptor` has the type
  ///    [DioExceptionType.receiveTimeout].
  ///  * A request rejected by a `CircuitBreakerInterceptor` has the type
  ///    [DioExceptionType.connectionError], and a `CircuitOpenException` as its
  ///    [DioException.error].
  ///
  /// ## Uploads
  ///
  /// The body of a request is held in memory so that it can be sent again,
  /// except for streams and large [FormData]. As a result, `onSendProgress`
  /// reports the progress of reading the body, not of sending it.
  void addInterceptors(
    List<Interceptor> interceptors, {
    int? maxBufferedBodyBytes,
  }) {
    final current = httpClientAdapter;
    final existing = current is InterceptedDioAdapter ? current : null;
    httpClientAdapter = InterceptedDioAdapter(
      existing?.inner ?? current,
      added: [...?existing?.added, ...interceptors],
      maxBufferedBodyBytes: maxBufferedBodyBytes ??
          existing?.maxBufferedBodyBytes ??
          5 * 1024 * 1024,
    );
  }
}

/// Applies a [CachePolicy] to a single request made with Dio.
extension CachePolicyOptions on CachePolicy {
  /// Returns options that make a request use this policy.
  ///
  /// This takes precedence over the policies configured on the
  /// [CacheInterceptor].
  ///
  /// The result is a copy of [options], if given, with the policy added.
  ///
  /// ```dart
  /// await dio.get<Object?>(
  ///   '/countries',
  ///   options: const CachePolicy.cacheFirst().toOptions(),
  /// );
  /// ```
  Options toOptions([Options? options]) => (options ?? Options()).copyWith(
        extra: {...?options?.extra, CachePolicy.extraKey: this},
      );
}
