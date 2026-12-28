/// Interceptors for REST and GraphQL APIs, independent of any client.
///
/// This library contains the interceptors themselves. To connect them to the
/// client of an application, import the library for that client instead. Each of
/// them exports this one as well:
///
///  * `package:request_interceptors/dio.dart` for Dio.
///  * `package:request_interceptors/graphql.dart` for `graphql_flutter` and `ferry`.
///
/// To write your own, extend [Interceptor].
library;

import 'src/core/interceptor.dart';

export 'src/core/failures.dart';
export 'src/core/intercepted_request.dart';
export 'src/core/intercepted_response.dart';
export 'src/core/interceptor.dart';
export 'src/core/request_key.dart' hide scopedRequestKey;
export 'src/core/request_semantics.dart';
export 'src/interceptors/auth/auth_interceptor.dart';
export 'src/interceptors/auth/token_source.dart';
export 'src/interceptors/buffering_interceptor.dart';
export 'src/interceptors/cache/cache_entry.dart';
export 'src/interceptors/cache/cache_interceptor.dart';
export 'src/interceptors/cache/cache_policy.dart';
export 'src/interceptors/cache/cache_store.dart';
export 'src/interceptors/cache/hive_cache_store.dart';
export 'src/interceptors/cache/memory_cache_store.dart';
export 'src/interceptors/circuit_breaker/circuit_breaker.dart'
    show CircuitState;
export 'src/interceptors/circuit_breaker/circuit_breaker_interceptor.dart';
export 'src/interceptors/deduplication_interceptor.dart';
export 'src/interceptors/logging/curl_interceptor.dart';
export 'src/interceptors/logging/logging_interceptor.dart';
export 'src/interceptors/logging/redactor.dart';
export 'src/interceptors/retry/retry_interceptor.dart';
export 'src/interceptors/retry/retry_policy.dart';
export 'src/interceptors/timeout_interceptor.dart';
