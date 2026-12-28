import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';

import '../../core/failures.dart';
import '../../core/intercepted_request.dart';
import '../../core/intercepted_response.dart';
import '../../core/interceptor.dart';
import '../../core/message_inspection.dart';
import '../../core/request_key.dart';
import '../../core/request_semantics.dart';
import 'cache_control.dart';
import 'cache_entry.dart';
import 'cache_policy.dart';
import 'cache_store.dart';

/// Stores responses, and uses them to answer later requests.
///
/// Only requests that are [RequestSemantics.safe] are cached, which includes
/// GraphQL queries. Only complete and
/// successful responses with status code 200 or 203 are stored.
///
/// An entry with an `ETag` is validated with `If-None-Match`, so that the
/// server does not have to send an unchanged body again. This applies to `GET`
/// and `HEAD` requests.
///
/// The `Cache-Control` header of a request is obeyed: `no-cache` forces the
/// use of the network, for example to implement pull-to-refresh, and `no-store`
/// bypasses the cache.
///
/// Responses that come from the cache carry the header [statusHeader].
///
/// ## Keeping users apart
///
/// Entries are stored separately for each set of request headers, and therefore
/// for each access token visible to the chain. Set [scopeFor] when the browser
/// manages cookies or the transport adds credentials outside the chain. Call
/// [clear] at sign-out when cached data should be deleted.
final class CacheInterceptor extends Interceptor {
  /// Creates an interceptor that keeps responses in [store].
  ///
  /// The [policy] applies to every request, unless [policyFor] returns another
  /// one, or the request carries its own under [CachePolicy.extraKey]:
  ///
  /// ```dart
  /// CacheInterceptor(
  ///   store: MemoryCacheStore(),
  ///   policy: const CachePolicy.networkFirst(),
  ///   policyFor: (request) => switch (request.operationName) {
  ///     'GetCountries' => const CachePolicy.cacheFirst(ttl: Duration(days: 1)),
  ///     'GetBalance' => const CachePolicy.noCache(),
  ///     _ => null,
  ///   },
  /// )
  /// ```
  ///
  /// The [keyBuilder] decides which requests share an entry. A custom one must
  /// take the credentials and the body of the request into account.
  ///
  /// The [maxEntryBytes] is the size of the largest body to store.
  ///
  /// The [onError] callback receives errors that are otherwise hidden from
  /// callers: those thrown by [store], and those that occur while an entry is
  /// updated in the background. If it is `null`, the first error of [store] is
  /// printed in debug mode.
  CacheInterceptor({
    required this.store,
    this.policy = const CachePolicy.networkFirst(),
    this.policyFor,
    this.keyBuilder = defaultRequestKey,
    this.scopeFor,
    this.maxEntryBytes = 2 * 1024 * 1024,
    this.onError,
  });

  /// The name of the header that tells how the cache produced a response.
  ///
  /// The value is one of the following:
  ///
  ///  * `fresh`: the entry was fresh, and the server was not contacted.
  ///  * `stale`: the entry was not known to be fresh, and was used anyway.
  ///  * `revalidated`: the server confirmed that the entry is current.
  ///  * `miss`: there was no entry, and [CacheMode.cacheOnly] was requested.
  ///
  /// The header is absent if the response comes from the server.
  static const String statusHeader = 'x-fetch-kit-cache';

  static const _bypassHeaders = [
    'if-match',
    'if-modified-since',
    'if-none-match',
    'if-range',
    'if-unmodified-since',
    'range',
  ];

  /// The place where responses are kept.
  final CacheStore store;

  /// The policy for requests for which [policyFor] does not choose another.
  final CachePolicy policy;

  /// Chooses the policy for a request.
  final RequestResolver<CachePolicy>? policyFor;

  /// Decides which requests share an entry.
  final RequestKeyBuilder keyBuilder;

  /// Partitions entries by session or tenant when credentials are hidden from
  /// this interceptor. Returning null or an empty string bypasses the cache.
  final RequestScopeResolver? scopeFor;

  /// The size of the largest body to store, in bytes.
  final int maxEntryBytes;

  /// Called with errors that do not affect the result of any request.
  final void Function(Object error, StackTrace stackTrace)? onError;

  final Set<String> _updating = {};
  bool _hasWarned = false;

  /// Incremented by every eviction, so that a response requested before the
  /// eviction is not stored after it.
  int _generation = 0;

  @override
  InterceptorStage get stage => InterceptorStage.cache;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) async {
    if (!_isCacheable(request)) return next(request);
    final policy = _policyOf(request);
    final requested = CacheControl.parse(request.header('cache-control'));
    if (policy.mode == CacheMode.noCache || requested.noStore) {
      return policy.mode == CacheMode.cacheOnly
          ? _missingResponse(request)
          : next(request);
    }

    final scope = scopeFor?.call(request);
    if (scopeFor != null && (scope == null || scope.isEmpty)) {
      return policy.mode == CacheMode.cacheOnly
          ? _missingResponse(request)
          : next(request);
    }
    final key = keyBuilder(request);
    final lookup = _Lookup(
      key: scope == null ? key : scopedRequestKey(key, scope),
      policy: policy,
      respectCacheControl:
          policy.respectCacheControl ?? request.method.toUpperCase() != 'POST',
      generation: _generation,
    );
    final entry = policy.mode == CacheMode.networkOnly
        ? null
        : await request.orAborted(_useStore(() => store.read(lookup.key)));
    final isFresh = entry != null && lookup.isFresh(entry);
    Future<InterceptedResponse> fetch(InterceptedRequest request) =>
        _fetch(request, next, lookup, entry);

    switch (policy.mode) {
      case CacheMode.cacheOnly:
        return entry == null
            ? _missingResponse(request)
            : _serve(entry, isFresh ? 'fresh' : 'stale');
      case CacheMode.cacheFirst when isFresh && !requested.noCache:
        return _serve(entry, 'fresh');
      case CacheMode.cacheAndNetwork when entry != null && !requested.noCache:
        // Without a ttl, every request updates the entry.
        if (isFresh && policy.ttl != null) return _serve(entry, 'fresh');
        if (!isFresh && !lookup.isUsableWhenStale(entry)) break;
        _update(lookup.key, () => fetch(request.detached()));
        return _serve(entry, isFresh ? 'fresh' : 'stale');
      default:
    }
    return fetch(request);
  }

  CachePolicy _policyOf(InterceptedRequest request) =>
      switch (request.extra[CachePolicy.extraKey]) {
        final CachePolicy policy => policy,
        _ => policyFor?.call(request) ?? policy,
      };

  /// Removes every entry for which [test] returns `true`.
  ///
  /// Use this after changing data on the server:
  ///
  /// ```dart
  /// await cache.evictWhere((entry) => entry.url.path.startsWith('/todos'));
  /// ```
  ///
  /// Responses to requests that are already in progress are not stored, because
  /// they may predate the change.
  ///
  /// Returns the number of entries that were removed.
  Future<int> evictWhere(bool Function(CacheEntry entry) test) {
    _generation++;
    return store.deleteWhere(test);
  }

  /// Removes every entry for the GraphQL operation called [operationName].
  ///
  /// Returns the number of entries that were removed. See [evictWhere].
  Future<int> evictOperation(String operationName) =>
      evictWhere((entry) => entry.operationName == operationName);

  /// Removes every entry. See [evictWhere].
  Future<void> clear() {
    _generation++;
    return store.clear();
  }

  bool _isCacheable(InterceptedRequest request) =>
      request.isReplayable &&
      request.semantics == RequestSemantics.safe &&
      const {
        'GET',
        'HEAD',
        'POST',
        'QUERY',
      }.contains(request.method.toUpperCase()) &&
      _bypassHeaders.every((name) => request.header(name) == null);

  Future<InterceptedResponse> _fetch(
    InterceptedRequest request,
    RequestHandler next,
    _Lookup lookup,
    CacheEntry? entry,
  ) async {
    final etag = const {'GET', 'HEAD'}.contains(request.method.toUpperCase())
        ? entry?.etag
        : null;
    final InterceptedResponse response;
    try {
      response = await next(
        etag == null ? request : request.withHeader('If-None-Match', etag),
      );
    } on Exception catch (error) {
      if (entry != null &&
          lookup.policy.staleIfError &&
          (isTransientFailure(error) || error is CircuitOpenException) &&
          lookup.isUsableWhenStale(entry)) {
        return _serve(entry, 'stale');
      }
      rethrow;
    }

    if (response.statusCode == 304 && entry != null && etag != null) {
      response.discard();
      final confirmed = entry.revalidated(response.headers, clock.now());
      await _write(lookup, confirmed);
      return _serve(confirmed, 'revalidated');
    }
    return _store(request, response, lookup);
  }

  /// Arranges for [response] to be stored, without delaying its delivery.
  Future<InterceptedResponse> _store(
    InterceptedRequest request,
    InterceptedResponse response,
    _Lookup lookup,
  ) async {
    final control = CacheControl.parse(response.headers['cache-control']);
    if (!const {200, 203}.contains(response.statusCode) ||
        response.isEventStream ||
        response.headers['vary']?.trim() == '*' ||
        (lookup.respectCacheControl && control.noStore) ||
        (response.contentLength ?? 0) > maxEntryBytes) {
      return response;
    }

    Future<void> storeBody(Uint8List bytes) async {
      final complete = response.withBodyBytes(bytes);
      if (bytes.length > maxEntryBytes || !isSuccess(request, complete)) {
        return;
      }
      final entry = CacheEntry(
        url: request.url,
        operationName: request.operationName,
        statusCode: response.statusCode,
        headers: {
          for (final MapEntry(:key, :value) in response.headers.entries)
            if (key.toLowerCase() != 'set-cookie') key: value,
        },
        bodyBytes: bytes,
        storedAt: clock.now(),
      );
      await _write(lookup, entry);
    }

    final bytes = response.bodyBytes;
    if (bytes != null) {
      await storeBody(bytes);
      return response;
    }

    // Copy the body as the caller reads it. It is stored only if the caller
    // reads all of it, and it arrives without errors.
    BytesBuilder? copy = BytesBuilder();
    return response.withBodyStream(
      response.openBody().transform(
            StreamTransformer.fromHandlers(
              handleData: (chunk, sink) {
                copy?.add(chunk);
                if ((copy?.length ?? 0) > maxEntryBytes) copy = null;
                sink.add(chunk);
              },
              handleError: (error, stackTrace, sink) {
                copy = null;
                sink.addError(error, stackTrace);
              },
              handleDone: (sink) async {
                final bytes = copy?.takeBytes();
                if (bytes != null) await storeBody(bytes);
                sink.close();
              },
            ),
          ),
    );
  }

  Future<void> _write(_Lookup lookup, CacheEntry entry) async {
    if (lookup.generation != _generation) return;
    await _useStore(() => store.write(lookup.key, entry));
  }

  /// Updates an entry in the background, unless that is already happening.
  void _update(String key, Future<InterceptedResponse> Function() fetch) {
    if (!_updating.add(key)) return;
    Future<void> update() async {
      try {
        // Reading the body to the end is what stores it.
        final response = await fetch();
        if (response.isEventStream) {
          response.discard();
        } else if (!response.isBuffered) {
          await response.openBody().drain<void>();
        }
      } catch (error, stackTrace) {
        onError?.call(error, stackTrace);
      } finally {
        _updating.remove(key);
      }
    }

    unawaited(update());
  }

  /// Runs [action], which uses the [store], without letting it fail.
  Future<T?> _useStore<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (error, stackTrace) {
      onError?.call(error, stackTrace);
      assert(() {
        // Without this, forgetting to initialize Hive would go unnoticed.
        if (onError == null && !_hasWarned) {
          _hasWarned = true;
          Zone.current.print(
            'request_interceptors: the cache is not working, because its store '
            'failed: $error',
          );
        }
        return true;
      }());
      return null;
    }
  }

  static InterceptedResponse _serve(CacheEntry entry, String status) =>
      InterceptedResponse.bytes(
        statusCode: entry.statusCode,
        headers: {...entry.headers, statusHeader: status},
        bodyBytes: entry.bodyBytes,
        url: entry.url,
      );

  static InterceptedResponse _missingResponse(InterceptedRequest request) =>
      InterceptedResponse.bytes(
        statusCode: 504,
        reasonPhrase: 'Not in cache',
        headers: const {statusHeader: 'miss'},
        bodyBytes: Uint8List(0),
        url: request.url,
      );
}

/// What is needed to read and write the entry for one request.
final class _Lookup {
  _Lookup({
    required this.key,
    required this.policy,
    required this.respectCacheControl,
    required this.generation,
  });

  final String key;
  final CachePolicy policy;
  final bool respectCacheControl;
  final int generation;

  bool isFresh(CacheEntry entry) => entry.isFresh(
        policy,
        clock.now(),
        respectCacheControl: respectCacheControl,
      );

  bool isUsableWhenStale(CacheEntry entry) => entry.isUsableWhenStale(
        policy,
        clock.now(),
        respectCacheControl: respectCacheControl,
      );
}
