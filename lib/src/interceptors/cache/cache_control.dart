/// The directives of a `Cache-Control` header that affect a private cache.
final class CacheControl {
  /// Parses the value of a `Cache-Control` header.
  ///
  /// A missing or malformed [header] results in no directives.
  factory CacheControl.parse(String? header) {
    final directives = <String, String>{};
    for (final part in (header ?? '').split(',')) {
      final separator = part.indexOf('=');
      final name = separator < 0 ? part : part.substring(0, separator);
      directives[name.trim().toLowerCase()] = separator < 0
          ? ''
          : part.substring(separator + 1).replaceAll('"', '').trim();
    }
    final seconds = int.tryParse(directives['max-age'] ?? '');
    return CacheControl._(
      noStore: directives.containsKey('no-store'),
      noCache: directives.containsKey('no-cache'),
      mustRevalidate: directives.containsKey('must-revalidate'),
      maxAge:
          seconds == null || seconds < 0 ? null : Duration(seconds: seconds),
    );
  }

  const CacheControl._({
    required this.noStore,
    required this.noCache,
    required this.mustRevalidate,
    required this.maxAge,
  });

  /// Whether the response must not be stored.
  final bool noStore;

  /// Whether the response must be validated every time before it is used.
  final bool noCache;

  /// Whether the response must not be used once it is stale.
  final bool mustRevalidate;

  /// How long the response is fresh, if specified.
  final Duration? maxAge;
}
