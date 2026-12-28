import 'dart:async';

import '../../core/intercepted_request.dart';
import '../../core/intercepted_response.dart';
import '../../core/interceptor.dart';
import 'redactor.dart';

/// Writes every request as a `curl` command, to be repeated in a terminal.
///
/// The [redactor] hides configured fields and headers. Payloads are opt-in.
final class CurlInterceptor extends Interceptor {
  /// Creates an interceptor that logs `curl` commands.
  ///
  /// The [log] function receives each command. By default, it is printed.
  ///
  /// The [redactor] removes secrets from commands.
  const CurlInterceptor({
    this.log = _print,
    this.redactor = const Redactor(),
    this.includeBody = false,
  });

  static void _print(String message) => Zone.current.print(message);

  /// Receives each command.
  final void Function(String command) log;

  /// Removes secrets from commands.
  final Redactor redactor;

  /// Includes the redacted payload in the command when explicitly enabled.
  final bool includeBody;

  @override
  InterceptorStage get stage => InterceptorStage.attempt;

  @override
  Future<InterceptedResponse> intercept(
    InterceptedRequest request,
    RequestHandler next,
  ) {
    try {
      log(_toCommand(request));
    } catch (_) {
      // Problems with logging must not affect the request.
    }
    return next(request);
  }

  String _toCommand(InterceptedRequest request) {
    final bytes = request.bodyBytes;
    return [
      'curl -X ${_quote(request.method)}',
      for (final MapEntry(:key, :value) in request.headers.entries)
        if (key.toLowerCase() != 'content-length')
          '-H ${_quote('$key: ${redactor.header(key, value)}')}',
      if (includeBody)
        if (bytes == null)
          "--data-binary '<streamed body>'"
        else if (bytes.isNotEmpty)
          '--data-raw '
              '${_quote(redactor.body(bytes, request.header('content-type')))}',
      _quote(redactor.url(request.url)),
    ].join(' ');
  }

  /// Quotes [text] for a POSIX shell.
  static String _quote(String text) => "'${text.replaceAll("'", r"'\''")}'";
}
