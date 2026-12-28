import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart' hide Interceptor;
import 'package:http/http.dart' as http;

import '../core/intercepted_request.dart';
import '../core/intercepted_response.dart';
import '../core/interceptor.dart';
import 'idle_timeout.dart';
import 'interceptor_chain.dart';
import 'platform_failure.dart' if (dart.library.io) 'platform_failure_io.dart';

/// A Dio adapter that passes requests through interceptors, and then to the
/// adapter that the application configured.
///
/// Working at this level, rather than as an interceptor of Dio, is what makes
/// it possible to send a request again without repeating the interceptors of
/// the application, and to send [FormData] again at all.
final class InterceptedDioAdapter implements HttpClientAdapter {
  /// Creates an adapter that sends requests with [inner].
  ///
  /// The [added] interceptors are those given by the application. A [FormData]
  /// that is no larger than [maxBufferedBodyBytes] is held in memory.
  InterceptedDioAdapter(
    this.inner, {
    required this.added,
    required this.maxBufferedBodyBytes,
  }) : _chain = InterceptorChain(added);

  /// The adapter that sends the requests.
  final HttpClientAdapter inner;

  /// The interceptors given by the application.
  final List<Interceptor> added;

  /// The size of the largest [FormData] to hold in memory, in bytes.
  final int maxBufferedBodyBytes;

  final InterceptorChain _chain;

  /// Sends a request through the interceptors.
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    // Completes when the caller cancels the request, or Dio closes the
    // response.
    final abort = Completer<void>();
    void cancel() {
      if (!abort.isCompleted) abort.complete();
    }

    cancelFuture?.then((_) => cancel()).ignore();

    final handle = _chain.bind((request) async {
      final body = await _transmit(options, request);
      // Dio applies this limit only to the body that it reads itself, which may
      // already have been buffered by an interceptor.
      final limit = options.receiveTimeout ?? Duration.zero;
      if (limit > Duration.zero) {
        body.stream = withIdleTimeout(
          body.stream,
          limit,
          () => DioException.receiveTimeout(
            timeout: limit,
            requestOptions: options,
          ),
        );
      }
      return _toInterceptedResponse(request, body);
    });

    try {
      final request = await _toInterceptedRequest(
        options,
        requestStream,
        abort.future,
      );
      final response = await handle(request);
      final metadata = response.transportMetadata;
      final origin = metadata is _DioResponseMetadata &&
              metadata.statusCode == response.statusCode
          ? metadata
          : null;
      return ResponseBody(
        response.openBody().map(_toUint8List).handleError(
              (Object error, StackTrace stackTrace) =>
                  Error.throwWithStackTrace(
                _toCallerError(error, options),
                stackTrace,
              ),
            ),
        response.statusCode,
        statusMessage: response.reasonPhrase,
        isRedirect: response.isRedirect,
        redirects: origin?.redirects,
        headers: _restoreHeaders(response.headers, origin?.headers),
        onClose: () {
          origin?.close();
          cancel();
        },
      )..extra = {...?origin?.extra};
    } catch (error, stackTrace) {
      Error.throwWithStackTrace(_toCallerError(error, options), stackTrace);
    }
  }

  /// Closes the inner adapter.
  ///
  /// If [force] is `true`, requests in progress are terminated.
  @override
  void close({bool force = false}) => inner.close(force: force);

  Future<InterceptedRequest> _toInterceptedRequest(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void> abortTrigger,
  ) async {
    final headers = {
      for (final MapEntry(:key, :value) in options.headers.entries)
        if (value != null)
          key: value is Iterable<Object?> ? value.join(', ') : '$value',
    };
    final prefersStreaming = options.responseType == ResponseType.stream ||
        options.onReceiveProgress != null;
    final isBuffered = switch (options.data) {
      Stream<Object?>() => false,
      FormData(:final length) => length <= maxBufferedBodyBytes,
      _ => true,
    };
    if (stream != null && !isBuffered) {
      return InterceptedRequest.streamed(
        method: options.method,
        url: options.uri,
        headers: headers,
        body: stream,
        abortTrigger: abortTrigger,
        extra: options.extra,
        prefersStreaming: prefersStreaming,
      );
    }
    return InterceptedRequest(
      method: options.method,
      url: options.uri,
      headers: headers,
      bodyBytes:
          stream == null ? null : await http.ByteStream(stream).toBytes(),
      abortTrigger: abortTrigger,
      extra: options.extra,
      prefersStreaming: prefersStreaming,
    );
  }

  /// Sends [request] with the inner adapter.
  Future<ResponseBody> _transmit(
    RequestOptions options,
    InterceptedRequest request,
  ) async {
    var isAborted = false;
    request.abortTrigger?.then((_) => isAborted = true).ignore();
    final hasNewUrl = request.url != options.uri;
    final hasBody = request.bodyBytes?.isNotEmpty ?? true;
    final pending = inner.fetch(
      options.copyWith(
        headers: {...request.headers},
        baseUrl: hasNewUrl ? '' : null,
        path: hasNewUrl ? '${request.url}' : null,
        queryParameters: hasNewUrl ? const {} : null,
      ),
      hasBody ? request.openBody().map(_toUint8List) : null,
      request.abortTrigger,
    );
    try {
      return await request.orAborted(pending);
    } catch (error, stackTrace) {
      if (isAborted) {
        // Not every adapter can cancel a request. Release a late response.
        pending
            .then((late) => _toInterceptedResponse(request, late).discard())
            .ignore();
        throw http.RequestAbortedException(request.url);
      }
      Error.throwWithStackTrace(_toChainError(error, request.url), stackTrace);
    }
  }

  InterceptedResponse _toInterceptedResponse(
    InterceptedRequest request,
    ResponseBody body,
  ) {
    final metadata = _DioResponseMetadata(body);
    final headers = {
      for (final MapEntry(:key, :value) in metadata.headers.entries)
        key: value.join(','),
    };
    return InterceptedResponse.stream(
      statusCode: body.statusCode,
      body: metadata.openBody().handleError(
            (Object error, StackTrace stackTrace) => Error.throwWithStackTrace(
              _toChainError(error, request.url),
              stackTrace,
            ),
          ),
      headers: headers,
      contentLength: int.tryParse(metadata.contentLength ?? ''),
      transportMetadata: metadata,
      url: request.url,
      reasonPhrase: body.statusMessage,
      isRedirect: body.isRedirect,
    );
  }

  /// Converts an error of the inner adapter to one that interceptors
  /// understand.
  static Object _toChainError(Object error, Uri url) => switch (error) {
        DioException(type: DioExceptionType.cancel) =>
          http.RequestAbortedException(
            url,
          ),
        DioException(
          type: DioExceptionType.connectionTimeout ||
              DioExceptionType.sendTimeout ||
              DioExceptionType.receiveTimeout ||
              DioExceptionType.connectionError,
        ) =>
          _InnerFailure(error, url),
        DioException(type: DioExceptionType.unknown, error: final Object cause)
            when isPlatformConnectionFailure(cause) =>
          _InnerFailure(error, url),
        _ when isPlatformConnectionFailure(error) => _InnerFailure(error, url),
        _ => error,
      };

  /// Converts an error of the chain to one that users of Dio expect.
  static Object _toCallerError(Object error, RequestOptions options) =>
      switch (error) {
        _InnerFailure(:final DioException original) => original.copyWith(
            requestOptions: options,
          ),
        // Dio wraps errors of other types on its own.
        _InnerFailure(:final original) => original,
        TimeoutException(:final duration) => DioException.receiveTimeout(
            timeout: duration ?? Duration.zero,
            requestOptions: options,
            error: error,
          ),
        http.RequestAbortedException() => DioException.requestCancelled(
            requestOptions: options,
            reason: error.message,
          ),
        http.ClientException(:final message) => DioException.connectionError(
            requestOptions: options,
            reason: message,
            error: error,
          ),
        _ => error,
      };

  static Uint8List _toUint8List(List<int> bytes) =>
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes);

  static Map<String, List<String>> _restoreHeaders(
    Map<String, String> headers,
    Map<String, List<String>>? original,
  ) {
    final previous = {
      for (final MapEntry(:key, :value) in (original ?? {}).entries)
        key.toLowerCase(): value,
    };
    return {
      for (final MapEntry(:key, :value) in headers.entries)
        key: _headerValues(key, value, previous[key.toLowerCase()]),
    };
  }

  static List<String> _headerValues(
    String name,
    String value,
    List<String>? original,
  ) {
    if (original != null && original.join(',') == value) return [...original];
    if (name.toLowerCase() == 'set-cookie') {
      return http.Response(
        '',
        200,
        headers: {'set-cookie': value},
      ).headersSplitValues['set-cookie']!;
    }
    return [value];
  }
}

final class _DioResponseMetadata {
  _DioResponseMetadata(this._body)
      : headers = {
          for (final MapEntry(:key, :value) in _body.headers.entries)
            key: [...value],
        },
        redirects = _body.redirects,
        extra = {..._body.extra};

  final ResponseBody _body;
  final Map<String, List<String>> headers;
  final List<RedirectRecord>? redirects;
  final Map<String, Object?> extra;
  bool _closed = false;

  int get statusCode => _body.statusCode;

  String? get contentLength {
    for (final MapEntry(:key, :value) in headers.entries) {
      if (key.toLowerCase() == 'content-length') return value.firstOrNull;
    }
    return null;
  }

  Stream<Uint8List> openBody() async* {
    try {
      yield* _body.stream;
    } finally {
      close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    // Dio exposes the close hook on ResponseBody for its adapter lifecycle.
    // ignore: invalid_use_of_internal_member
    _body.close();
  }
}

/// Carries a connection failure of the inner adapter through the chain, whose
/// interceptors recognize it by its supertype.
final class _InnerFailure extends http.ClientException {
  _InnerFailure(this.original, Uri url)
      : super(
            switch (original) {
              DioException(:final message?) => message,
              _ => '$original',
            },
            url);

  /// The error as thrown by the inner adapter.
  final Object original;
}
