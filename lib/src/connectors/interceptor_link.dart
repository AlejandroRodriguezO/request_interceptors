import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:gql/ast.dart';
import 'package:gql_exec/gql_exec.dart';
import 'package:gql_http_link/gql_http_link.dart';
import 'package:gql_link/gql_link.dart';
import 'package:http/http.dart' as http;

import '../core/failures.dart';
import '../core/graphql_document.dart';
import '../core/intercepted_request.dart';
import '../core/intercepted_response.dart';
import '../core/interceptor.dart';
import 'interceptor_chain.dart';
import 'link_http_client.dart';
import 'platform_failure.dart' if (dart.library.io) 'platform_failure_io.dart';

/// Connects interceptors to a GraphQL client, such as that of
/// `graphql_flutter` or `ferry`.
///
/// Place it directly before the link that sends requests:
///
/// ```dart
/// const url = 'https://api.example.com/graphql';
///
/// final link = Link.from([
///   InterceptorLink(url, interceptors: [
///     AuthInterceptor(tokenSource: tokens, hosts: {'api.example.com'}),
///     const RetryInterceptor(),
///   ]),
///   HttpLink(url),
/// ]);
/// ```
///
/// Headers set by an `AuthInterceptor` and others reach the server through
/// [HttpLinkHeaders]. Links placed after this one can add headers that it does
/// not see. Configure `scopeFor` on the cache and deduplication interceptors
/// when the transport or browser adds credentials outside the chain.
///
/// Subscriptions and requests with `@defer` or `@stream` pass through as streams.
/// Return false from [shouldIntercept] for other requests with multiple results.
/// Use [InterceptorLinkHttpClient] with `HttpLink` for transport cancellation.
///
/// ## Errors
///
/// Errors of the following link are passed on unchanged. Errors that
/// interceptors create, such as a `CircuitOpenException` or a
/// [TimeoutException], are the [LinkException.originalException] of a
/// [ServerException].
///
/// ## Cache
///
/// GraphQL clients usually have a cache of their own, which also knows how to
/// update queries after a mutation. Prefer that one to a `CacheInterceptor`.
class InterceptorLink extends Link {
  /// Creates a link that passes queries and mutations through [interceptors].
  ///
  /// The [url] is the address of the server, the same as that of the link that
  /// sends the requests. Interceptors use it to recognize the server, for
  /// example to decide whether it may receive the access token.
  ///
  /// The [interceptors] are sorted by [Interceptor.stage], so their order does
  /// not matter.
  ///
  /// The [serializer] and [parser] convert requests and responses. Pass the
  /// same ones as to the link that sends the requests, if you customized them.
  InterceptorLink(
    String url, {
    required List<Interceptor> interceptors,
    this.serializer = const RequestSerializer(),
    this.parser = const ResponseParser(),
    this.shouldIntercept,
  })  : url = Uri.parse(url),
        _chain = InterceptorChain(interceptors);

  /// The address of the server.
  final Uri url;

  /// Converts requests to the form that interceptors see.
  final RequestSerializer serializer;

  /// Converts responses that do not come from the following link, but from a
  /// cache.
  final ResponseParser parser;

  /// Selects requests with a single response for interception.
  final bool Function(Request request)? shouldIntercept;

  final InterceptorChain _chain;

  /// What the following link produced for a response: a [Response], or a
  /// [_LinkError].
  static final Expando<Object> _origins = Expando();

  @override
  Stream<Response> request(Request request, [NextLink? forward]) {
    if (forward == null) {
      throw StateError('InterceptorLink must be followed by another link');
    }
    if (!(shouldIntercept?.call(request) ?? true)) return forward(request);
    final incremental = _IncrementalDirectiveVisitor();
    request.operation.document.accept(incremental);
    if (incremental.found) return forward(request);

    final json = serializer.serializeRequest(request);
    if (_isSubscription(json)) return forward(request);

    final abort = Completer<void>();
    late final StreamController<Response> controller;
    Future<void> run() async {
      try {
        final response = await _run(request, json, forward, abort.future);
        if (!abort.isCompleted) controller.add(response);
      } catch (error, stackTrace) {
        if (!abort.isCompleted) controller.addError(error, stackTrace);
      }
      unawaited(controller.close());
    }

    controller = StreamController<Response>(
      onListen: run,
      onCancel: () {
        if (!abort.isCompleted) abort.complete();
      },
    );
    return controller.stream;
  }

  static bool _isSubscription(Map<String, Object?> json) {
    final name = json['operationName'];
    final operations = parseGraphQLOperations('${json['query']}') ?? const [];
    return operations.any(
      (operation) =>
          operation.type == GraphQLOperationType.subscription &&
          (name == null || operation.name == name),
    );
  }

  Future<Response> _run(
    Request request,
    Map<String, Object?> json,
    NextLink forward,
    Future<void> abortTrigger,
  ) async {
    final handle = _chain.bind(
      (intercepted) => _transmit(request, forward, intercepted),
    );
    try {
      final headers = request.context.entry<HttpLinkHeaders>()?.headers;
      final response = await handle(
        _toInterceptedRequest(json, headers ?? const {}, abortTrigger),
      );
      return _toResponse(await response.buffer());
    } on _LinkFailure catch (failure) {
      Error.throwWithStackTrace(failure.original, failure.stackTrace);
    } on LinkException {
      rethrow;
    } on Exception catch (error, stackTrace) {
      Error.throwWithStackTrace(
        ServerException(
          originalException: error,
          originalStackTrace: stackTrace,
        ),
        stackTrace,
      );
    }
  }

  InterceptedRequest _toInterceptedRequest(
    Map<String, Object?> json,
    Map<String, String> headers,
    Future<void> abortTrigger,
  ) {
    var hasFiles = false;
    final body = utf8.encode(
      jsonEncode(
        json,
        toEncodable: (value) {
          if (value is http.MultipartFile) {
            hasFiles = true;
            return null;
          }
          return (value as dynamic).toJson();
        },
      ),
    );
    final allHeaders = {'content-type': 'application/json', ...headers};
    // A file can be read only once, so the request must not be repeated.
    return hasFiles
        ? InterceptedRequest.streamed(
            method: 'POST',
            url: url,
            headers: allHeaders,
            body: Stream.value(body),
            abortTrigger: abortTrigger,
          )
        : InterceptedRequest(
            method: 'POST',
            url: url,
            headers: allHeaders,
            bodyBytes: body,
            abortTrigger: abortTrigger,
          );
  }

  /// Sends [original] to the following link, with the headers of
  /// [intercepted].
  Future<InterceptedResponse> _transmit(
    Request original,
    NextLink forward,
    InterceptedRequest intercepted,
  ) async {
    final request = original.updateContextEntry<HttpLinkHeaders>(
      (_) => HttpLinkHeaders(headers: {...intercepted.headers}),
    );
    final result = Completer<Response>();
    late final StreamSubscription<Response> subscription;
    void finish(void Function() complete) {
      if (result.isCompleted) return;
      complete();
      subscription.cancel().ignore();
    }

    try {
      subscription = runWithLinkAbort(
        intercepted.abortTrigger,
        () => forward(request).listen(
          (response) => finish(() => result.complete(response)),
          onError: (Object error, StackTrace stackTrace) =>
              finish(() => result.completeError(error, stackTrace)),
          onDone: () => finish(
            () => result.completeError(
              StateError('The link after InterceptorLink sent no response'),
            ),
          ),
        ),
      );
      intercepted.abortTrigger
          ?.then(
            (_) => finish(
              () => result.completeError(http.RequestAbortedException(url)),
            ),
          )
          .ignore();

      return _fromResponse(await result.future);
    } on Exception catch (error, stackTrace) {
      return _fromError(error, stackTrace);
    }
  }

  InterceptedResponse _fromResponse(Response response) {
    final context = response.context.entry<HttpLinkResponseContext>();
    return _createResponse(
      context?.statusCode ?? 200,
      response.response,
      context?.headers,
      origin: response,
    );
  }

  /// Converts [error] to a response if the server sent one, or else throws an
  /// error that interceptors understand.
  InterceptedResponse _fromError(Exception error, StackTrace stackTrace) {
    final (int? status, Map<String, String>? headers) = switch (error) {
      HttpLinkServerException(:final response) ||
      HttpLinkParserException(
        :final response,
      ) =>
        (response.statusCode, response.headers),
      ServerException(:final statusCode) => (statusCode, null),
      _ => (null, null),
    };
    if (status != null && status >= 300) {
      return _createResponse(
        status,
        error is ServerException ? error.parsedResponse?.response : null,
        headers,
        origin: _LinkError(error, stackTrace),
      );
    }
    final cause = error is LinkException ? error.originalException : error;
    if (cause is http.RequestAbortedException) throw cause;
    if (cause != null &&
        (isTransientFailure(cause) || isPlatformConnectionFailure(cause))) {
      throw _LinkFailure(error, stackTrace, url);
    }
    Error.throwWithStackTrace(error, stackTrace);
  }

  InterceptedResponse _createResponse(
    int statusCode,
    Map<String, Object?>? json,
    Map<String, String>? headers, {
    required Object origin,
  }) {
    final response = InterceptedResponse.bytes(
      statusCode: statusCode,
      headers: {...?headers, 'content-type': 'application/json'},
      bodyBytes: utf8.encode(jsonEncode(json ?? const <String, Object?>{})),
      url: url,
    );
    _origins[response] = origin;
    return response;
  }

  Response _toResponse(InterceptedResponse response) {
    switch (_origins[response]) {
      case final Response original:
        return original;
      case _LinkError(:final error, :final stackTrace):
        Error.throwWithStackTrace(error, stackTrace);
    }
    // The response was created by an interceptor, for example from a cache.
    final Uint8List bytes = response.bodyBytes!;
    final json = bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes));
    final parsed = json is Map<String, Object?>
        ? parser.parseResponse(json).withContextEntry(
              HttpLinkResponseContext(
                statusCode: response.statusCode,
                headers: {...response.headers},
              ),
            )
        : null;
    if (parsed == null || response.statusCode >= 300) {
      throw ServerException(
        parsedResponse: parsed,
        statusCode: response.statusCode,
      );
    }
    return parsed;
  }
}

/// An error with which the following link reported a response.
final class _LinkError {
  _LinkError(this.error, this.stackTrace);

  final Exception error;
  final StackTrace stackTrace;
}

/// Carries a connection failure of the following link through the chain, whose
/// interceptors recognize it by its supertype.
final class _LinkFailure extends http.ClientException {
  _LinkFailure(this.original, this.stackTrace, Uri url)
      : super(
            switch (original) {
              LinkException(originalException: final cause?) => '$cause',
              _ => '$original',
            },
            url);

  final Exception original;
  final StackTrace stackTrace;
}

final class _IncrementalDirectiveVisitor extends RecursiveVisitor {
  bool found = false;

  @override
  void visitDirectiveNode(DirectiveNode node) {
    if (node.name.value == 'defer' || node.name.value == 'stream') {
      found = true;
    }
  }
}
