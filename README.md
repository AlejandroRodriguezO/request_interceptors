# request_interceptors

Interceptors for the Dio client or GraphQL link that your application already
has. Add the ones you need.

| Interceptor | What it does |
| --- | --- |
| `AuthInterceptor` | Adds the access token, and refreshes it once for all concurrent rejections. |
| `CacheInterceptor` | Answers from a cache in memory or on disk. |
| `DeduplicationInterceptor` | Sends identical concurrent requests only once. |
| `CircuitBreakerInterceptor` | Fails fast while a server is down. |
| `RetryInterceptor` | Repeats failed requests with exponential backoff and jitter. |
| `TimeoutInterceptor` | Limits each attempt and signals cancellation. |
| `LoggingInterceptor`, `CurlInterceptor` | Log requests with configurable redaction. |

Interceptors run in stage order. Interceptors in the same stage run in the order
you add them.

## Installation

Use Dart 3.5 or later. Add `request_interceptors` from pub.dev.

```sh
dart pub add request_interceptors
```

For a Flutter app, use `flutter pub add request_interceptors`. Either command
adds a hosted dependency to your `pubspec.yaml`.

```yaml
dependencies:
  request_interceptors: ^0.1.1
```

## Run the example

```sh
dart run example/request_interceptors_example.dart
```

The demo starts a local server and gives both clients a `HiveCacheStore` in a
temporary directory. Dio shares a retry after HTTP 503 and then hits the cache.
Two GraphQL queries make one HTTP request even though the server sends
`no-store`. The demo then closes Hive and stops the server. Both clients reopen
the box and read their persisted responses offline. The temporary files are
deleted on exit.

## Dio

```dart
import 'package:dio/dio.dart';
import 'package:request_interceptors/dio.dart';

final dio = Dio(BaseOptions(baseUrl: 'https://api.example.com'));

dio.addInterceptors([
  const RetryInterceptor(),
  AuthInterceptor(
    tokenSource: MyTokenSource(),
    hosts: {'api.example.com'},
    onSessionExpired: showSignIn,
  ),
  CacheInterceptor(store: MemoryCacheStore()),
  const LoggingInterceptor(),
]);
```

Use `dio.addInterceptor(...)` to add a single interceptor from this package.
`MyTokenSource` and `showSignIn` represent your app's session code. You can omit
`AuthInterceptor` for public endpoints.

Interceptors in `dio.interceptors` keep working, and run first. Errors are still
`DioException`s. If you replace `dio.httpClientAdapter`, do so before adding
interceptors.

## GraphQL

Place an `InterceptorLink` directly before the link that sends requests:

```dart
import 'package:graphql_flutter/graphql_flutter.dart';
import 'package:request_interceptors/graphql.dart';

const url = 'https://api.example.com/graphql';

final client = GraphQLClient(
  cache: GraphQLCache(),
  link: Link.from([
    InterceptorLink(url, interceptors: [
      AuthInterceptor(tokenSource: MyTokenSource(), hosts: {'api.example.com'}),
      const RetryInterceptor(),
      const TimeoutInterceptor(),
    ]),
    HttpLink(url, httpClient: InterceptorLinkHttpClient()),
  ]),
);
```

- By default, retries, caching, and deduplication apply to queries.
- An `UNAUTHENTICATED` error refreshes the token, even with status code 200. If
  your server uses another code, pass `unauthenticatedErrorCodes` to
  `AuthInterceptor`, for example `{'invalid-jwt'}` for Hasura.
- Subscriptions and operations with `@defer` or `@stream` pass through to the
  downstream link. Configure `shouldIntercept` to bypass other operations that
  emit multiple results.
- `InterceptorLinkHttpClient` connects timeouts and listener cancellation to an
  abort-capable HTTP client. With a custom terminating link, transport
  cancellation depends on that link.
- `graphql_flutter` has its own cache, which updates queries after a mutation.
  Prefer it to `CacheInterceptor`.

If you send GraphQL with Dio, use `dio.addInterceptors` instead. It recognizes
GraphQL without further configuration.

## Sharing interceptors

If your application uses both Dio and GraphQL, give both the same
`AuthInterceptor`. The token is then refreshed only once for the two of them.
After refreshing, authentication replays safe requests by default. Use
`shouldReplay` to opt a write into replay when your API guarantees idempotency.

If credentials come from browser cookies or headers added by the terminating
link, set `scopeFor` on both the cache and deduplication interceptors. Return
an opaque session or tenant identifier that changes when the credentials
change. Return `null` to bypass sharing for that request. Clear persistent
entries at sign-out when the data should be deleted.

## Cache policies

Cache policies work with REST and GraphQL.

| Policy | Reads the cache | Uses the network | Stores the response |
| --- | --- | --- | --- |
| `cacheFirst` | Yes | On a miss or when the entry needs revalidation | Yes |
| `cacheAndNetwork` | Yes | On a miss or when an update is due | Yes |
| `networkOnly` | No | Always | Yes |
| `cacheOnly` | Yes | Never | No |
| `noCache` | No | Always | No |
| `networkFirst` (default) | Yes, for revalidation or fallback | Always | Yes |

Use `ttl` to set how long an entry stays fresh. For REST, response directives
such as `Cache-Control: max-age` can set the freshness lifetime. When
`cacheAndNetwork` serves a cached result and starts a background refresh, a later
request can read the update once it completes. A `cacheOnly` miss on a
cache-eligible request returns status 504.

GraphQL POST queries follow the app's cache policy by default, even when the
response sends `Cache-Control: no-cache` or `no-store`. Set
`respectCacheControl: true` on a policy to honor those response directives.

Choose a policy for all requests, by request, or in a single place:

```dart
final cache = CacheInterceptor(
  store: HiveCacheStore(),
  policy: const CachePolicy.networkFirst(),
  policyFor: (request) => switch (request.url.path) {
    '/countries' => const CachePolicy.cacheFirst(ttl: Duration(days: 1)),
    '/balance' => const CachePolicy.noCache(),
    _ => null, // Selects the default.
  },
);

// With Dio, for a single request:
await dio.get('/news', options: const CachePolicy.cacheOnly().toOptions());
```

After a change:

```dart
await cache.evictWhere((entry) => entry.url.path.startsWith('/todos'));
await cache.evictOperation('GetTodos'); // GraphQL
await cache.clear(); // When the user signs out.
```

Initialize Hive before using `HiveCacheStore`. In Flutter, call
`await Hive.initFlutter()` from `hive_flutter`. In a Dart app, configure a
directory with `Hive.init(path)` or pass a path to `HiveCacheStore`. Pass an
`encryptionCipher` to protect personal data stored on disk.
`MemoryCacheStore` lives for the lifetime of the store instance. Implement
`CacheStore` to use another backend.

Run the Hive persistence tests on the Dart VM.

```sh
dart test test/hive_cache_store_test.dart test/integration_test.dart
```

These tests use temporary Hive boxes on disk. The integration test closes the
server and reopens the cache before reading the same Dio and GraphQL responses.

## Writing an interceptor

```dart
final class LocaleInterceptor extends Interceptor {
  const LocaleInterceptor(this.locale);

  final String locale;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) =>
      next(request.withHeader('Accept-Language', locale));
}
```

It works with Dio and with GraphQL links. Dio has a class called
`Interceptor` too, so import Dio with `hide Interceptor` in that file.

## Architecture

| Directory | Responsibility |
| --- | --- |
| `core` | The abstractions: requests, responses, `Interceptor`, and telling REST and GraphQL apart. |
| `interceptors` | One responsibility each, depending only on `core`. |
| `connectors` | Connect the interceptors to Dio and to GraphQL links. |

## Limitations

- The interceptor chain buffers up to 10 MiB of a Dio response by default.
  Larger bodies, event streams, downloads, and requests with
  `onReceiveProgress` pass through as streams. Add a `BufferingInterceptor` to
  change the limit. GraphQL terminating links such as `HttpLink` can buffer and
  parse the response before handing it to the interceptor chain.
- Logging records error types and redacts configured header and field names.
  `CurlInterceptor` includes payloads only with `includeBody: true`. Free-text
  bodies require `Redactor(allowTextBodies: true)`.
- Multipart requests larger than 5 MiB and streams are not repeated, neither
  after a failure nor after the token was refreshed. With a GraphQL link, neither
  are other uploads.
- With Dio, `onSendProgress` reports the progress of reading the body into
  memory, except for streams and large `FormData`.
