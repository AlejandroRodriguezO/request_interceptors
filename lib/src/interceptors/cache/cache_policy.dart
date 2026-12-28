/// The strategy for choosing between the cache and the network.
///
/// All but [networkFirst] correspond to the `FetchPolicy` of the same name in
/// the `graphql` and `graphql_flutter` packages.
enum CacheMode {
  /// Uses the cache if it has an entry, and the network otherwise.
  cacheFirst,

  /// Uses the cache if it has an entry, and updates it from the network.
  cacheAndNetwork,

  /// Uses the network, and stores the response in the cache.
  networkOnly,

  /// Uses the network, and falls back to the cache if it is unreachable.
  networkFirst,

  /// Uses the cache, and never the network.
  cacheOnly,

  /// Uses the network, and neither reads nor writes the cache.
  noCache,
}

/// Configures how a request uses the cache.
///
/// | Policy | Reads the cache | Uses the network | Stores the response |
/// | --- | --- | --- | --- |
/// | [CachePolicy.cacheFirst] | Yes | If there is no entry | Yes |
/// | [CachePolicy.cacheAndNetwork] | Yes | Always | Yes |
/// | [CachePolicy.networkOnly] | No | Always | Yes |
/// | [CachePolicy.networkFirst] | If the server is unreachable | Always | Yes |
/// | [CachePolicy.cacheOnly] | Yes | Never | No |
/// | [CachePolicy.noCache] | No | Always | No |
final class CachePolicy {
  const CachePolicy._(
    this.mode, {
    this.ttl,
    this.maxStale,
    this.staleIfError = false,
    this.respectCacheControl,
  });

  /// Creates a policy that uses the network only if there is no entry.
  ///
  /// The [ttl] is how long an entry is used. If it is `null`, entries are used
  /// until they are evicted, as in `graphql_flutter`. A `max-age` specified by
  /// the server takes precedence, subject to [respectCacheControl].
  ///
  /// If [staleIfError] is `true`, an entry older than that is still used when
  /// the server is unreachable. The [maxStale] limits for how much longer. If
  /// it is `null`, there is no limit.
  ///
  /// See [CachePolicy.respectCacheControl] for [respectCacheControl].
  const CachePolicy.cacheFirst({
    Duration? ttl,
    Duration? maxStale,
    bool staleIfError = true,
    bool? respectCacheControl,
  }) : this._(
          CacheMode.cacheFirst,
          ttl: ttl,
          maxStale: maxStale,
          staleIfError: staleIfError,
          respectCacheControl: respectCacheControl,
        );

  /// Creates a policy that answers from the cache immediately, and updates the
  /// entry from the network in the background.
  ///
  /// A request has only one response, so its caller receives the entry, and the
  /// next request receives the update.
  ///
  /// The [ttl] is how long an entry is used without updating it. If it is
  /// `null`, the entry is updated by every request.
  ///
  /// The [maxStale] limits for how long after that an entry is used at all. If
  /// it is `null`, there is no limit.
  ///
  /// See [CachePolicy.respectCacheControl] for [respectCacheControl].
  const CachePolicy.cacheAndNetwork({
    Duration? ttl,
    Duration? maxStale,
    bool? respectCacheControl,
  }) : this._(
          CacheMode.cacheAndNetwork,
          ttl: ttl,
          maxStale: maxStale,
          staleIfError: true,
          respectCacheControl: respectCacheControl,
        );

  /// Creates a policy that always uses the network, and stores the response for
  /// requests with other policies.
  ///
  /// If the server is unreachable, the request fails.
  ///
  /// See [CachePolicy.respectCacheControl] for [respectCacheControl].
  const CachePolicy.networkOnly({bool? respectCacheControl})
      : this._(
          CacheMode.networkOnly,
          respectCacheControl: respectCacheControl,
        );

  /// Creates a policy that prefers the network, and uses the cache while the
  /// server is unreachable.
  ///
  /// The [maxStale] limits the age of the entries used in that case, in
  /// addition to any `max-age` specified by the server. If it is `null`, entries
  /// of any age are used.
  ///
  /// See [CachePolicy.respectCacheControl] for [respectCacheControl].
  const CachePolicy.networkFirst({
    Duration? maxStale,
    bool? respectCacheControl,
  }) : this._(
          CacheMode.networkFirst,
          ttl: Duration.zero,
          maxStale: maxStale,
          staleIfError: true,
          respectCacheControl: respectCacheControl,
        );

  /// Creates a policy that never uses the network.
  ///
  /// Entries are used whatever their age. If there is none, the request
  /// completes with an empty response whose status code is 504.
  const CachePolicy.cacheOnly() : this._(CacheMode.cacheOnly);

  /// Creates a policy that bypasses the cache.
  const CachePolicy.noCache() : this._(CacheMode.noCache);

  /// The key in `InterceptedRequest.extra` under which a request can carry its
  /// own policy.
  ///
  /// With Dio, use `toOptions` on a policy instead of using this directly.
  static const String extraKey = 'fetch_kit.cachePolicy';

  /// The strategy for choosing between the cache and the network.
  final CacheMode mode;

  /// How long an entry is fresh, unless the server specifies otherwise.
  ///
  /// If this is `null`, time alone does not make an entry stale.
  final Duration? ttl;

  /// How long an entry can be used after it stopped being fresh, or `null` if
  /// there is no limit.
  final Duration? maxStale;

  /// Whether an entry that is not fresh is used when the server is unreachable.
  final bool staleIfError;

  /// Whether the `Cache-Control` header of responses is obeyed.
  ///
  /// If it is, responses marked `no-store` are not stored, and `max-age`,
  /// `no-cache`, and `must-revalidate` limit the use of an entry.
  ///
  /// If this is `null`, the header is obeyed except for `POST` requests. HTTP
  /// caching does not apply to those, and GraphQL servers tend to forbid it
  /// without considering clients: Apollo Server sends `no-store` by default.
  final bool? respectCacheControl;
}
