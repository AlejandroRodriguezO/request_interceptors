import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

/// An HTTP response travelling back through a chain of interceptors.
///
/// The body is either buffered, in which case [bodyBytes] is available and the
/// body can be read any number of times, or streamed, in which case [openBody]
/// can be called only once.
///
/// An interceptor that receives a response and does not return it must call
/// [discard], so that the underlying connection is released.
final class InterceptedResponse {
  /// Creates a response whose body is held in memory.
  ///
  /// The [statusCode] is the HTTP status, and [bodyBytes] the complete body.
  ///
  /// The [headers] are copied, and looked up without regard to case.
  ///
  /// The [contentLength] defaults to the length of [bodyBytes].
  ///
  /// The [url] is the address that the response came from, after redirects.
  ///
  /// The [reasonPhrase] is the text that accompanies the status code, and
  /// [isRedirect] tells whether the response is, or results from, a redirect.
  InterceptedResponse.bytes({
    required this.statusCode,
    required Uint8List this.bodyBytes,
    Map<String, String> headers = const {},
    int? contentLength,
    this.url,
    this.reasonPhrase,
    this.isRedirect = false,
    this.transportMetadata,
  })  : headers = CaseInsensitiveMap<String>.from(headers),
        contentLength = contentLength ?? bodyBytes.length,
        _bodyStream = null;

  /// Creates a response whose body is read from [body], which is listened to at
  /// most once.
  ///
  /// The [statusCode] is the HTTP status.
  ///
  /// The [headers] are copied, and looked up without regard to case.
  ///
  /// The [contentLength] is the size of the body in bytes, or `null` if it is
  /// not known in advance.
  ///
  /// The [url] is the address that the response came from, after redirects.
  ///
  /// The [reasonPhrase] is the text that accompanies the status code, and
  /// [isRedirect] tells whether the response is, or results from, a redirect.
  InterceptedResponse.stream({
    required this.statusCode,
    required Stream<List<int>> body,
    Map<String, String> headers = const {},
    this.contentLength,
    this.url,
    this.reasonPhrase,
    this.isRedirect = false,
    this.transportMetadata,
  })  : headers = CaseInsensitiveMap<String>.from(headers),
        bodyBytes = null,
        // Without the cast, transforming a Stream<Uint8List> fails at run time.
        _bodyStream = body.cast<List<int>>();

  static const _streamingMediaTypes = {
    'text/event-stream',
    'multipart/mixed',
    'multipart/x-mixed-replace',
    'application/x-ndjson',
    'application/jsonl',
  };

  static const _maxDrainedBytes = 64 * 1024;

  /// The HTTP status code.
  final int statusCode;

  /// The headers, which are looked up without regard to case.
  final Map<String, String> headers;

  /// The complete body, or `null` if the body is streamed.
  ///
  /// The contents must not be modified, because they can be shared between
  /// several responses.
  final Uint8List? bodyBytes;

  final Stream<List<int>>? _bodyStream;

  /// The size of the body in bytes, or `null` if it is not known in advance.
  final int? contentLength;

  /// The address that the response came from, after redirects, if known.
  final Uri? url;

  /// The text that accompanies [statusCode], if the server sent any.
  final String? reasonPhrase;

  /// Whether this response is, or results from, a redirect.
  final bool isRedirect;

  /// Transport-specific details retained when the body is transformed.
  final Object? transportMetadata;

  /// Whether the complete body is available in [bodyBytes].
  bool get isBuffered => bodyBytes != null;

  /// Whether the body delivers events over time, such as a server-sent event
  /// stream or an incrementally delivered GraphQL response.
  ///
  /// Such a body may never end, so interceptors must not wait for all of it.
  bool get isEventStream {
    final contentType = headers['content-type'];
    if (contentType == null) return false;
    final mediaType = contentType.split(';').first.trim().toLowerCase();
    return _streamingMediaTypes.contains(mediaType);
  }

  /// Returns the body as a stream.
  ///
  /// If the response is not [isBuffered], this can be called only once.
  Stream<List<int>> openBody() {
    final bytes = bodyBytes;
    return bytes == null ? _bodyStream! : Stream.value(bytes);
  }

  /// Reads the whole body into memory, and returns a buffered response.
  ///
  /// Returns this response if it is already buffered.
  ///
  /// Throws an [http.ClientException] if the connection fails before the body
  /// is complete.
  Future<InterceptedResponse> buffer() async {
    if (isBuffered) return this;
    final Uint8List bytes;
    try {
      bytes = await http.ByteStream(openBody()).toBytes();
    } catch (error, stackTrace) {
      Error.throwWithStackTrace(_bodyError(error), stackTrace);
    }
    return withBodyBytes(bytes);
  }

  /// Buffers up to [maxBytes], retaining a stream if the body is larger.
  ///
  /// When the size is unknown, the stream contains everything already read,
  /// followed by the unread remainder of the original body.
  Future<InterceptedResponse> bufferUpTo(int maxBytes) {
    if (isBuffered || (contentLength ?? 0) > maxBytes) {
      return Future.value(this);
    }

    final result = Completer<InterceptedResponse>();
    final prefix = BytesBuilder();
    late final StreamSubscription<List<int>> source;
    StreamController<List<int>>? remainder;
    source = openBody().listen(
      (chunk) {
        final stream = remainder;
        if (stream != null) {
          stream.add(chunk);
        } else if (chunk.length <= maxBytes - prefix.length) {
          prefix.add(chunk);
        } else {
          source.pause();
          final rest = remainder = StreamController<List<int>>(
            onListen: () => source.resume(),
            onPause: source.pause,
            onResume: source.resume,
            onCancel: source.cancel,
          );
          if (prefix.isNotEmpty) rest.add(prefix.takeBytes());
          rest.add(chunk);
          result.complete(withBodyStream(rest.stream));
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        final stream = remainder;
        if (stream == null) {
          result.completeError(_bodyError(error), stackTrace);
        } else {
          stream.addError(error, stackTrace);
          unawaited(stream.close());
        }
      },
      onDone: () {
        final stream = remainder;
        if (stream == null) {
          result.complete(withBodyBytes(prefix.takeBytes()));
        } else {
          unawaited(stream.close());
        }
      },
      cancelOnError: true,
    );
    return result.future;
  }

  Object _bodyError(Object error) => switch (error) {
        http.ClientException() || TimeoutException() => error,
        Exception() => http.ClientException(
            'Failed to read the response body: $error',
            url,
          ),
        _ => error,
      };

  /// Returns a buffered copy of this response whose body is [bytes].
  InterceptedResponse withBodyBytes(Uint8List bytes) =>
      InterceptedResponse.bytes(
        statusCode: statusCode,
        bodyBytes: bytes,
        headers: headers,
        contentLength: contentLength,
        url: url,
        reasonPhrase: reasonPhrase,
        isRedirect: isRedirect,
        transportMetadata: transportMetadata,
      );

  /// Returns a copy of this response whose body is read from [body].
  InterceptedResponse withBodyStream(Stream<List<int>> body) =>
      InterceptedResponse.stream(
        statusCode: statusCode,
        body: body,
        headers: headers,
        contentLength: contentLength,
        url: url,
        reasonPhrase: reasonPhrase,
        isRedirect: isRedirect,
        transportMetadata: transportMetadata,
      );

  /// Releases the resources held by a response that will not be used.
  ///
  /// Reads small bodies to the end so that the connection can be reused, and
  /// cancels all others. Does nothing if the response is buffered.
  void discard() {
    if (isBuffered) return;
    final length = contentLength;
    final subscription = openBody().listen(null, onError: (Object _) {});
    if (isEventStream || length == null || length > _maxDrainedBytes) {
      subscription.cancel().ignore();
    }
  }
}
