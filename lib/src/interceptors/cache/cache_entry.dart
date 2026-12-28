import 'dart:convert';
import 'dart:typed_data';

import 'package:http_parser/http_parser.dart';

import 'cache_control.dart';
import 'cache_policy.dart';

/// A stored response.
///
/// Entries can be converted to and from JSON with [toJson] and
/// [CacheEntry.fromJson], which makes it easy to implement a persistent
/// `CacheStore`.
final class CacheEntry {
  /// Creates an entry for a response.
  ///
  /// The [url] is the address of the request, and [operationName] the name of
  /// its GraphQL operation, if any. Both serve to select entries for eviction.
  ///
  /// The [statusCode], [headers], and [bodyBytes] are those of the response.
  ///
  /// The [storedAt] is the time at which the server last confirmed that the
  /// response is current.
  CacheEntry({
    required this.url,
    required this.statusCode,
    required Map<String, String> headers,
    required this.bodyBytes,
    required this.storedAt,
    this.operationName,
  }) : headers = CaseInsensitiveMap<String>.from(headers);

  /// Creates an entry from the result of [toJson].
  ///
  /// Throws a [FormatException] if [json] is malformed.
  factory CacheEntry.fromJson(Map<String, Object?> json) {
    final operationName = json['operationName'];
    if (json
        case {
          'url': final String url,
          'statusCode': final int statusCode,
          'headers': final Map<String, Object?> headers,
          'body': final String body,
          'storedAt': final int storedAt,
        } when operationName is String?) {
      return CacheEntry(
        url: Uri.parse(url),
        statusCode: statusCode,
        headers: {
          for (final MapEntry(:key, :value) in headers.entries) key: '$value',
        },
        bodyBytes: base64Decode(body),
        storedAt: DateTime.fromMillisecondsSinceEpoch(storedAt, isUtc: true),
        operationName: operationName,
      );
    }
    throw const FormatException('Malformed cache entry');
  }

  /// The address of the request.
  final Uri url;

  /// The name of the GraphQL operation in the request, if any.
  final String? operationName;

  /// The status code of the response.
  final int statusCode;

  /// The headers of the response, which are looked up without regard to case.
  final Map<String, String> headers;

  /// The complete body of the response.
  final Uint8List bodyBytes;

  /// The time at which the server last confirmed that the response is current.
  final DateTime storedAt;

  /// The validator that lets the server confirm that the response is current.
  String? get etag => headers['etag'];

  late final CacheControl _cacheControl =
      CacheControl.parse(headers['cache-control']);

  /// Whether the entry is fresh at the time [now] under [policy].
  ///
  /// The `Cache-Control` header of the response is taken into account if
  /// [respectCacheControl] is `true`.
  bool isFresh(
    CachePolicy policy,
    DateTime now, {
    required bool respectCacheControl,
  }) {
    final limit = _freshness(policy, respectCacheControl);
    return limit == null || now.difference(storedAt) < limit;
  }

  /// Whether the entry can be used at the time [now] under [policy], even
  /// though it is not fresh.
  ///
  /// The `Cache-Control` header of the response is taken into account if
  /// [respectCacheControl] is `true`.
  bool isUsableWhenStale(
    CachePolicy policy,
    DateTime now, {
    required bool respectCacheControl,
  }) {
    if (respectCacheControl &&
        (_cacheControl.noCache || _cacheControl.mustRevalidate)) {
      return false;
    }
    final maxStale = policy.maxStale;
    if (maxStale == null) return true;
    final limit = _freshness(policy, respectCacheControl) ?? Duration.zero;
    return now.difference(storedAt) <= limit + maxStale;
  }

  /// Returns how long the entry is fresh, or `null` if there is no limit.
  Duration? _freshness(CachePolicy policy, bool respectCacheControl) {
    if (!respectCacheControl) return policy.ttl;
    if (_cacheControl.noCache) return Duration.zero;
    return _cacheControl.maxAge ?? policy.ttl;
  }

  /// Returns a copy of this entry that the server confirmed at the time [now].
  ///
  /// The [newHeaders] are those of the 304 response, and replace the stored
  /// ones. Headers that describe the body are kept.
  CacheEntry revalidated(Map<String, String> newHeaders, DateTime now) =>
      CacheEntry(
        url: url,
        operationName: operationName,
        statusCode: statusCode,
        headers: {
          ...headers,
          for (final MapEntry(:key, :value) in newHeaders.entries)
            if (!key.toLowerCase().startsWith('content-') &&
                key.toLowerCase() != 'set-cookie')
              key.toLowerCase(): value,
        },
        bodyBytes: bodyBytes,
        storedAt: now,
      );

  /// Converts this entry to a map that can be encoded as JSON.
  Map<String, Object?> toJson() => {
        'url': '$url',
        'operationName': operationName,
        'statusCode': statusCode,
        'headers': {...headers},
        'body': base64Encode(bodyBytes),
        'storedAt': storedAt.millisecondsSinceEpoch,
      };
}
