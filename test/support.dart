import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:request_interceptors/request_interceptors.dart';

import 'intercepted_client.dart';

export 'intercepted_client.dart';

final apiUrl = Uri.parse('https://api.test/items');
final graphqlUrl = Uri.parse('https://api.test/graphql');

typedef Responder = FutureOr<http.StreamedResponse> Function(
  http.BaseRequest request,
  String body,
);

/// A client that records requests and honors abort triggers.
class FakeClient extends http.BaseClient {
  FakeClient(this.respond);

  Responder respond;
  final List<http.BaseRequest> requests = [];
  final List<String> bodies = [];
  bool isClosed = false;

  int get count => requests.length;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    final body = utf8.decode(await request.finalize().toBytes());
    bodies.add(body);
    final response = Future.sync(() => respond(request, body));
    final trigger = request is http.Abortable ? request.abortTrigger : null;
    if (trigger == null) return response;
    return Future.any([
      response,
      trigger.then((_) => throw http.RequestAbortedException(request.url)),
    ]);
  }

  @override
  void close() => isClosed = true;
}

http.StreamedResponse reply(
  Object? body, {
  int status = 200,
  Map<String, String> headers = const {},
  bool announceLength = true,
}) {
  final bytes = utf8.encode(body is String ? body : jsonEncode(body));
  return http.StreamedResponse(
    Stream.value(bytes),
    status,
    contentLength: announceLength ? bytes.length : null,
    headers: {'content-type': 'application/json', ...headers},
  );
}

Future<http.Response> graphql(
  http.Client client,
  String query, {
  Map<String, Object?>? variables,
  String? operationName,
}) =>
    client.post(
      graphqlUrl,
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'query': query,
        if (variables != null) 'variables': variables,
        if (operationName != null) 'operationName': operationName,
      }),
    );

InterceptedRequest request({
  String method = 'GET',
  Uri? url,
  Map<String, String> headers = const {},
  String body = '',
}) =>
    InterceptedRequest(
      method: method,
      url: url ?? apiUrl,
      headers: headers,
      bodyBytes: Uint8List.fromList(utf8.encode(body)),
    );

const noWait = RetryPolicy(baseDelay: Duration.zero);

InterceptedClient chainClient({
  required List<Interceptor> interceptors,
  http.Client? inner,
}) =>
    InterceptedClient(
      inner ?? http.Client(),
      interceptors: interceptors,
    );

InterceptedClient standardClient({
  http.Client? inner,
  AuthInterceptor? auth,
  CacheInterceptor? cache,
  DeduplicationInterceptor? deduplication,
  CircuitBreakerInterceptor? circuitBreaker,
  RetryInterceptor? retry,
  TimeoutInterceptor? timeout,
  List<Interceptor> logging = const [],
}) =>
    chainClient(
      inner: inner,
      // Deliberately not in the order in which they have to run.
      interceptors: [
        ...logging,
        ...[timeout, retry, circuitBreaker, deduplication, cache, auth]
            .whereType<Interceptor>(),
      ],
    );
