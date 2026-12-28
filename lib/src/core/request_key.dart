import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'intercepted_request.dart';

/// Computes a string that is equal for requests that are interchangeable.
typedef RequestKeyBuilder = String Function(InterceptedRequest request);

/// Gives requests a stable, opaque session or tenant identity.
typedef RequestScopeResolver = String? Function(InterceptedRequest request);

/// Includes the scope even when the application provides a custom key.
String scopedRequestKey(String key, String scope) =>
    sha256.convert(utf8.encode(jsonEncode([scope, key]))).toString();

/// The headers that [defaultRequestKey] ignores, in lower case.
///
/// They vary between otherwise identical requests without affecting the
/// response.
const Set<String> defaultIgnoredKeyHeaders = {
  'cache-control',
  'idempotency-key',
  'pragma',
  'traceparent',
  'tracestate',
  'x-correlation-id',
  'x-request-id',
};

/// Returns a digest of the method, address, headers, and body of [request].
///
/// Including the body tells apart GraphQL operations, which share an address.
/// Including the headers keeps the responses of different users and languages
/// separate. Because the key is a SHA-256 digest, it does not reveal
/// credentials when it is written to disk.
///
/// Headers in [defaultIgnoredKeyHeaders] are left out.
///
/// Throws a [StateError] if [request] is not
/// [InterceptedRequest.isReplayable], since its body cannot be read.
String defaultRequestKey(InterceptedRequest request) {
  final body = request.bodyBytes;
  if (body == null) {
    throw StateError('Cannot compute a key for a request with a streamed body');
  }
  final headers = [
    for (final MapEntry(:key, :value) in request.headers.entries)
      if (!defaultIgnoredKeyHeaders.contains(key.toLowerCase()))
        [key.toLowerCase(), value],
  ]..sort((a, b) => a.first.compareTo(b.first));
  final head = jsonEncode([
    request.method.toUpperCase(),
    '${request.url.removeFragment()}',
    headers,
  ]);
  final bytes = BytesBuilder(copy: false)
    ..add(utf8.encode(head))
    ..addByte(0)
    ..add(body);
  return sha256.convert(bytes.takeBytes()).toString();
}
