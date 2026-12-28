import 'dart:async';

import 'package:http/http.dart' as http;

/// HTTP transport for a GraphQL `HttpLink` that honors interceptor timeouts
/// and listener cancellation when the underlying client supports abortion.
final class InterceptorLinkHttpClient extends http.BaseClient {
  /// Uses [inner] for network requests and closes it when this client is closed.
  InterceptorLinkHttpClient({http.Client? inner})
      : _inner = inner ?? http.Client();

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final abort = Zone.current[_abortKey] as Future<void>?;
    if (abort == null) return _inner.send(request);
    final existing = request is http.Abortable ? request.abortTrigger : null;
    final trigger = existing == null ? abort : Future.any([abort, existing]);
    return _inner.send(_AbortableLinkRequest(request, trigger));
  }

  @override
  void close() => _inner.close();
}

final _abortKey = Object();

/// Runs a downstream link with the current attempt's cancellation signal.
T runWithLinkAbort<T>(Future<void>? abort, T Function() run) =>
    runZoned(run, zoneValues: {_abortKey: abort});

final class _AbortableLinkRequest extends http.BaseRequest with http.Abortable {
  _AbortableLinkRequest(this._original, this.abortTrigger)
      : super(_original.method, _original.url) {
    headers.addAll(_original.headers);
    followRedirects = _original.followRedirects;
    maxRedirects = _original.maxRedirects;
    persistentConnection = _original.persistentConnection;
  }

  final http.BaseRequest _original;

  @override
  final Future<void> abortTrigger;

  @override
  int? get contentLength => _original.contentLength;

  @override
  http.ByteStream finalize() {
    super.finalize();
    final body = _original.finalize();
    // MultipartRequest adds its boundary when finalized.
    headers.addAll(_original.headers);
    return body;
  }
}
