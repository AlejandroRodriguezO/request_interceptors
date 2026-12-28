import 'package:http/http.dart' as http;
import 'package:request_interceptors/request_interceptors.dart';
import 'package:request_interceptors/src/connectors/interceptor_chain.dart';

/// Runs interceptors in front of a client, without Dio or a GraphQL link.
///
/// This keeps the tests of the interceptors independent of the connectors.
class InterceptedClient extends http.BaseClient {
  InterceptedClient(this._inner, {required List<Interceptor> interceptors})
      : _chain = InterceptorChain(interceptors);

  final http.Client _inner;
  final InterceptorChain _chain;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request.finalize();
    final abortTrigger =
        request is http.Abortable ? request.abortTrigger : null;
    final response = await _chain.bind(_transmit)(
      request is http.Request
          ? InterceptedRequest(
              method: request.method,
              url: request.url,
              headers: request.headers,
              bodyBytes: await body.toBytes(),
              abortTrigger: abortTrigger,
            )
          : InterceptedRequest.streamed(
              method: request.method,
              url: request.url,
              headers: request.headers,
              body: body,
              abortTrigger: abortTrigger,
            ),
    );
    return http.StreamedResponse(
      response.openBody(),
      response.statusCode,
      headers: response.headers,
      contentLength: response.contentLength,
      request: request,
    );
  }

  Future<InterceptedResponse> _transmit(InterceptedRequest request) async =>
      toInterceptedResponse(
        await _inner.send(
          http.AbortableRequest(
            request.method,
            request.url,
            abortTrigger: request.abortTrigger,
          )
            ..bodyBytes = await http.ByteStream(request.openBody()).toBytes()
            ..headers.addAll(request.headers),
        ),
      );

  @override
  void close() => _inner.close();
}

InterceptedResponse toInterceptedResponse(http.StreamedResponse response) =>
    InterceptedResponse.stream(
      statusCode: response.statusCode,
      body: response.stream,
      headers: response.headers,
      contentLength: response.contentLength,
    );
