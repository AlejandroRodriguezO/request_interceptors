import 'dart:async';

import 'package:clock/clock.dart';

import '../../core/intercepted_request.dart';
import '../../core/intercepted_response.dart';
import '../../core/interceptor.dart';
import 'redactor.dart';

/// How much a [LoggingInterceptor] writes about each request.
enum LogDetail {
  /// The method, address, status code, and duration.
  basic,

  /// Everything in [basic], and the headers.
  headers,

  /// Everything in [headers], and the bodies.
  bodies,
}

/// Writes a message for every request, and for its response or error.
///
/// The [redactor] hides configured fields and headers. Use [LogDetail.bodies]
/// for debugging with data you can safely log.
///
/// The bodies of event streams and downloads are not logged.
///
/// Messages look as follows:
///
/// ```text
/// --> POST https://api.example.com/graphql (GetUser)
/// <-- 200 POST https://api.example.com/graphql (GetUser) 84ms
/// ```
final class LoggingInterceptor extends Interceptor {
  /// Creates an interceptor that logs requests.
  ///
  /// The [log] function receives each message, which can have several lines. By
  /// default, messages are printed. In a Flutter application, consider passing
  /// `debugPrint`, or a function that calls `log` from `dart:developer`.
  ///
  /// The [detail] determines how much is written.
  ///
  /// The [redactor] removes secrets from messages.
  ///
  /// The [maxBodyLength] is the number of characters after which a body is cut
  /// off.
  const LoggingInterceptor({
    this.log = _print,
    this.detail = LogDetail.basic,
    this.redactor = const Redactor(),
    this.maxBodyLength = 2000,
  });

  static void _print(String message) => Zone.current.print(message);

  /// Receives each message.
  final void Function(String message) log;

  /// How much is written about each request.
  final LogDetail detail;

  /// Removes secrets from messages.
  final Redactor redactor;

  /// The number of characters after which a body is cut off.
  final int maxBodyLength;

  @override
  InterceptorStage get stage => InterceptorStage.attempt;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) async {
    _write(() => _describe(
          '--> ${_summarize(request)}',
          request.headers,
          () => _bodyText(request.bodyBytes == null
              ? null
              : redactor.body(
                  request.bodyBytes!, request.header('content-type'))),
        ));
    final stopwatch = clock.stopwatch()..start();
    try {
      final response = await next(request);
      _write(() => _describe(
            '<-- ${response.statusCode} ${_summarize(request)} '
            '${stopwatch.elapsedMilliseconds}ms',
            response.headers,
            () => _bodyText(response.bodyBytes == null
                ? null
                : redactor.body(
                    response.bodyBytes!, response.headers['content-type'])),
          ));
      return response;
    } catch (error) {
      _write(() => '<-- ${_summarize(request)} '
          '${stopwatch.elapsedMilliseconds}ms ${error.runtimeType}');
      rethrow;
    }
  }

  String _summarize(InterceptedRequest request) {
    final name = request.operationName;
    return '${request.method} ${redactor.url(request.url)}'
        '${name == null ? '' : ' ($name)'}';
  }

  String _describe(
    String summary,
    Map<String, String> headers,
    String Function() body,
  ) {
    final lines = [summary];
    if (detail != LogDetail.basic) {
      headers.forEach(
        (name, value) => lines.add('$name: ${redactor.header(name, value)}'),
      );
    }
    if (detail == LogDetail.bodies) {
      final text = body();
      if (text.isNotEmpty) lines.add(text);
    }
    return lines.join('\n');
  }

  String _bodyText(String? body) {
    if (body == null) return '<streamed body>';
    return body.length <= maxBodyLength
        ? body
        : '${body.substring(0, maxBodyLength)}… (${body.length} characters)';
  }

  /// Logs the result of [message]. Problems with logging must not affect the
  /// request.
  void _write(String Function() message) {
    try {
      log(message());
    } catch (_) {
      // There is no sensible place to report this to.
    }
  }
}
