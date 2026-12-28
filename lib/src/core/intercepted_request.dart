import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import 'message_inspection.dart';
import 'request_semantics.dart';

/// An immutable HTTP request travelling through a chain of interceptors.
///
/// Interceptors never modify a request. They derive a new one with
/// [withHeader], [withoutHeader], or [copyWith], and pass that on instead.
final class InterceptedRequest {
  /// Creates a request whose body is held in memory.
  ///
  /// The [method] is the HTTP method, and [url] the absolute address to send
  /// the request to.
  ///
  /// The [headers] are copied, and looked up without regard to case.
  ///
  /// The [bodyBytes] default to an empty body.
  ///
  /// The request is cancelled when [abortTrigger] completes. That future must
  /// not complete with an error.
  ///
  /// The [extra] values are passed on to interceptors, and never sent.
  ///
  /// If [prefersStreaming] is `true`, interceptors do not wait for the whole
  /// response body unless they have to.
  InterceptedRequest({
    required String method,
    required Uri url,
    Map<String, String> headers = const {},
    Uint8List? bodyBytes,
    Future<void>? abortTrigger,
    Map<String, Object?> extra = const {},
    bool prefersStreaming = false,
  }) : this._(
          method: method,
          url: url,
          headers: headers,
          bodyBytes: bodyBytes ?? Uint8List(0),
          bodyStream: null,
          contentLength: bodyBytes?.length ?? 0,
          abortTrigger: abortTrigger,
          extra: extra,
          prefersStreaming: prefersStreaming,
        );

  /// Creates a request whose body is read from [body], and which is therefore
  /// not [isReplayable].
  ///
  /// The [contentLength] is the size of the body in bytes, or `null` if it is
  /// not known in advance.
  ///
  /// The other arguments are the same as for [InterceptedRequest.new].
  InterceptedRequest.streamed({
    required String method,
    required Uri url,
    required Stream<List<int>> body,
    int? contentLength,
    Map<String, String> headers = const {},
    Future<void>? abortTrigger,
    Map<String, Object?> extra = const {},
    bool prefersStreaming = false,
  }) : this._(
          method: method,
          url: url,
          headers: headers,
          bodyBytes: null,
          // Without the cast, transforming a Stream<Uint8List> fails at run
          // time.
          bodyStream: body.cast<List<int>>(),
          contentLength: contentLength,
          abortTrigger: abortTrigger,
          extra: extra,
          prefersStreaming: prefersStreaming,
        );

  InterceptedRequest._({
    required this.method,
    required this.url,
    required Map<String, String> headers,
    required this.bodyBytes,
    required Stream<List<int>>? bodyStream,
    required this.contentLength,
    required this.abortTrigger,
    required this.extra,
    required this.prefersStreaming,
  })  : headers = Map.unmodifiable(CaseInsensitiveMap<String>.from(headers)),
        _caseInsensitiveHeaders = CaseInsensitiveMap<String>.from(headers),
        _bodyStream = bodyStream;

  /// The HTTP method, such as `GET`.
  final String method;

  /// The absolute address that the request is sent to.
  final Uri url;

  /// An unmodifiable view of the headers, with their original names.
  ///
  /// Use [header] to look up a header without regard to case.
  final Map<String, String> headers;

  final CaseInsensitiveMap<String> _caseInsensitiveHeaders;

  /// The body, or `null` if the body is streamed.
  ///
  /// The contents must not be modified, because they are shared between copies
  /// of the request.
  final Uint8List? bodyBytes;

  final Stream<List<int>>? _bodyStream;

  /// The size of the body in bytes, or `null` if it is not known in advance.
  final int? contentLength;

  /// A future that cancels the request when it completes, if any.
  final Future<void>? abortTrigger;

  /// Values that the caller attached to the request for use by interceptors.
  ///
  /// With Dio, these are the values of `Options.extra`. They are never sent.
  final Map<String, Object?> extra;

  /// Whether the caller wants to receive the response body as it arrives.
  ///
  /// With Dio, this is `true` for downloads, and for requests that report their
  /// progress. Interceptors should then not wait for the whole body.
  final bool prefersStreaming;

  /// Whether the request can be sent more than once.
  ///
  /// This is `false` when the body is a stream, since a stream can only be read
  /// once.
  bool get isReplayable => _bodyStream == null;

  /// The effect that sending this request has on the server.
  late final RequestSemantics semantics = semanticsOf(this);

  /// The name of the GraphQL operation in this request, if it has one.
  late final String? operationName = operationNameOf(this);

  /// Returns the value of the header called [name], ignoring case.
  ///
  /// Returns `null` if there is no such header.
  String? header(String name) => _caseInsensitiveHeaders[name];

  /// Returns a copy of this request with the header [name] set to [value].
  ///
  /// Replaces any existing header whose name differs only by case.
  InterceptedRequest withHeader(String name, String value) =>
      copyWith(headers: {..._headersWithout(name), name: value});

  /// Returns a copy of this request without the header [name], ignoring case.
  InterceptedRequest withoutHeader(String name) =>
      copyWith(headers: _headersWithout(name));

  Map<String, String> _headersWithout(String name) => {
        for (final MapEntry(:key, :value) in headers.entries)
          if (key.toLowerCase() != name.toLowerCase()) key: value,
      };

  /// Returns a copy of this request with the given values replaced.
  ///
  /// The [url] replaces the address, [headers] replaces all of the headers, and
  /// [abortTrigger] replaces the future that cancels the request.
  InterceptedRequest copyWith({
    Uri? url,
    Map<String, String>? headers,
    Future<void>? abortTrigger,
  }) =>
      _copy(
        url: url,
        headers: headers,
        abortTrigger: abortTrigger ?? this.abortTrigger,
      );

  /// Returns a copy of this request that its caller can no longer cancel.
  ///
  /// Use this for work that outlives the caller, such as refreshing a cache
  /// entry in the background.
  InterceptedRequest detached() => _copy(abortTrigger: null);

  InterceptedRequest _copy({
    Uri? url,
    Map<String, String>? headers,
    required Future<void>? abortTrigger,
  }) =>
      InterceptedRequest._(
        method: method,
        url: url ?? this.url,
        headers: headers ?? this.headers,
        bodyBytes: bodyBytes,
        bodyStream: _bodyStream,
        contentLength: contentLength,
        abortTrigger: abortTrigger,
        extra: extra,
        prefersStreaming: prefersStreaming,
      );

  /// Returns the body as a stream.
  ///
  /// If the request is not [isReplayable], this can be called only once.
  Stream<List<int>> openBody() {
    final bytes = bodyBytes;
    return bytes == null ? _bodyStream! : Stream.value(bytes);
  }

  /// Completes like [future], or fails with [http.RequestAbortedException] if
  /// the request is cancelled first.
  ///
  /// Interceptors must use this for any wait that is not itself a call to the
  /// next handler, such as a delay between attempts, so that cancelling a
  /// request takes effect immediately.
  Future<T> orAborted<T>(Future<T> future) {
    final trigger = abortTrigger;
    if (trigger == null) return future;
    return Future.any([
      future,
      trigger.then<T>((_) => throw http.RequestAbortedException(url)),
    ]);
  }
}
